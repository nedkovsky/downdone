import CoreFoundation
import Foundation

/// Public, UI-ready live file availability state.
/// Strictly separates `isOriginalVerified` (S4.1/S4.2a live check) from `canStartTransfer`
/// (always `false` in S4.2a; enabled only after grant & direct transfer negotiation in S4.3+).
struct SpaceLiveFileStatus: Equatable, Sendable {
    let itemId: String
    let contentVersion: String
    let effectiveAvailability: SpaceFileAvailability
    let verificationState: SpaceFileVerificationState
    let failedHealth: SharedSpaceBindingHealth?
    let reason: SpaceFileAvailabilityReason
    let isOriginalVerified: Bool
    let canStartTransfer: Bool

    init(
        itemId: String,
        contentVersion: String,
        effectiveAvailability: SpaceFileAvailability,
        verificationState: SpaceFileVerificationState,
        failedHealth: SharedSpaceBindingHealth?,
        reason: SpaceFileAvailabilityReason
    ) {
        self.itemId = itemId
        self.contentVersion = contentVersion
        self.effectiveAvailability = effectiveAvailability
        self.verificationState = verificationState
        self.failedHealth = failedHealth
        self.reason = reason
        self.isOriginalVerified = (
            effectiveAvailability == .available
                && verificationState == .verified
                && reason == .available
        )
        self.canStartTransfer = false
    }
}

enum SpaceFileStatusEvent: Equatable, Sendable {
    case snapshot([String: SpaceLiveFileStatus], accessGeneration: UInt64, statusSeq: UInt64)
    case updated(changed: [SpaceLiveFileStatus], removedItemIds: [String], accessGeneration: UInt64, statusSeq: UInt64)
    case cleared(reason: SpaceFileAvailabilityReason)
}

struct SpaceFileStatusHostMetrics: Equatable, Sendable {
    var documentLoads: Int = 0
    var documentWrites: Int = 0
    var snapshotFramesSent: Int = 0
    var deltaFramesSent: Int = 0
    var bytesSent: Int = 0
    var maxSubscriberQueueFrames: Int = 0
    var maxSubscriberQueueBytes: Int = 0
    var subscriberQueueOverflows: Int = 0
    var acceptedReports: Int = 0
    var rejectedReports: Int = 0
}

/// Portable wire protocol v1, strict validation, byte-budgeted pagination,
/// bounded owner verification runner, and subscriber state machine for live
/// shared-space file availability carried inside the reliable catalog v2 DataChannel.
enum SpaceFileStatus {
    enum Limits {
        static let protocolVersion = 1
        static let maxFrameBytes = 32_768
        static let maxControlFrameBytes = 512
        static let maxInvalidateFrameBytes = 8_192
        static let maxReportItemsPerFrame = 128
        static let maxEntriesPerFrame = 200
        static let maxRemovedIdsPerFrame = 200
        static let maxSubscriberQueueFrames = 64
        static let maxSubscriberQueueBytes = 524_288
        static let transportHighWaterBytes = 262_144
        static let maxGuestPendingDeltas = 64
        static let maxSnapshotResyncRetries = 3
        static let maxSnapshotPages = 1_000
        static let maxConcurrentOwnerVerifications = 4
        static let maxTotalSnapshotEntries = SharedSpaceLimits.current.maxItemsPerSpace
        static let maxTimestampMs: Int64 = 9_007_199_254_740_991
    }

    static let subscribeType = "SPACE_FILE_STATUS_SUBSCRIBE"
    static let sessionType = "SPACE_FILE_STATUS_SESSION"
    static let reportType = "SPACE_FILE_STATUS_REPORT"
    static let invalidateType = "SPACE_FILE_STATUS_INVALIDATE"
    static let snapshotType = "SPACE_FILE_STATUS_SNAPSHOT"
    static let deltaType = "SPACE_FILE_STATUS_DELTA"

    static func isFileStatusMessageType(_ type: String) -> Bool {
        type.hasPrefix("SPACE_FILE_STATUS_")
    }

    // MARK: - Strict Primitives

    static func parseVersion1(_ raw: Any?) -> Bool {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              let value = Int(exactly: number.doubleValue) else {
            return false
        }
        return value == Limits.protocolVersion
    }

    static func parseNonNegativeInt(_ raw: Any?, max: Int) -> Int? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              let value = Int(exactly: number.doubleValue),
              value >= 0, value <= max else {
            return nil
        }
        return value
    }

    static func parseCanonicalUInt64(_ raw: Any?, minimum: UInt64 = 0) -> UInt64? {
        guard let text = raw as? String, !text.isEmpty,
              text.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = UInt64(text),
              String(value) == text,
              value >= minimum else {
            return nil
        }
        return value
    }

    static func parseTimestampMs(_ raw: Any?) -> Int64? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              let value = Int64(exactly: number.doubleValue),
              value >= 0, value <= Limits.maxTimestampMs else {
            return nil
        }
        return value
    }

    static func isValidIdentifier(_ raw: String, maxBytes: Int = 128) -> Bool {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return (try? SharedSpaceValidator.validateIdentifier(raw, field: "id", maxBytes: maxBytes)) != nil
    }

    static func isValidSha256HexLower(_ raw: String) -> Bool {
        raw.utf8.count == 64 && raw.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
        }
    }

    private static func decodeJSONObject(_ data: Data, maxBytes: Int) -> [String: Any]? {
        guard !data.isEmpty, data.count <= maxBytes,
              data.first(where: { ![9, 10, 13, 32].contains($0) }) == 123,
              !data.contains(0),
              String(data: data, encoding: .utf8) != nil,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private static func encodeJSONObject(_ object: [String: Any], maxBytes: Int) -> Data? {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.withoutEscapingSlashes]
        ), data.count <= maxBytes else {
            return nil
        }
        return data
    }

    // MARK: - Wire Frames

    struct SubscribeFrame: Equatable, Sendable {
        let accessGeneration: UInt64

        func encoded(maxBytes: Int = Limits.maxControlFrameBytes) -> Data? {
            let limit = min(Limits.maxControlFrameBytes, maxBytes)
            return encodeJSONObject([
                "type": subscribeType,
                "file_status_version": Limits.protocolVersion,
                "access_generation": String(accessGeneration),
            ], maxBytes: limit)
        }

        static func decode(_ data: Data, maxBytes: Int = Limits.maxControlFrameBytes) -> SubscribeFrame? {
            guard let obj = decodeJSONObject(data, maxBytes: min(Limits.maxControlFrameBytes, maxBytes)) else {
                return nil
            }
            return decode(obj)
        }

        static func decode(_ obj: [String: Any]) -> SubscribeFrame? {
            guard obj.count == 3,
                  obj["type"] as? String == subscribeType,
                  parseVersion1(obj["file_status_version"]),
                  let generation = parseCanonicalUInt64(obj["access_generation"]) else {
                return nil
            }
            return SubscribeFrame(accessGeneration: generation)
        }
    }

    struct SessionFrame: Equatable, Sendable {
        let spaceId: String
        let accessGeneration: UInt64
        let checkSessionId: String

        func encoded(maxBytes: Int = Limits.maxControlFrameBytes) -> Data? {
            guard isValidIdentifier(spaceId), isValidIdentifier(checkSessionId) else { return nil }
            let limit = min(Limits.maxControlFrameBytes, maxBytes)
            return encodeJSONObject([
                "type": sessionType,
                "file_status_version": Limits.protocolVersion,
                "space_id": spaceId,
                "access_generation": String(accessGeneration),
                "check_session_id": checkSessionId,
            ], maxBytes: limit)
        }

        static func decode(_ data: Data, maxBytes: Int = Limits.maxControlFrameBytes) -> SessionFrame? {
            guard let obj = decodeJSONObject(data, maxBytes: min(Limits.maxControlFrameBytes, maxBytes)) else {
                return nil
            }
            return decode(obj)
        }

        static func decode(_ obj: [String: Any]) -> SessionFrame? {
            guard obj.count == 5,
                  obj["type"] as? String == sessionType,
                  parseVersion1(obj["file_status_version"]),
                  let spaceId = obj["space_id"] as? String, isValidIdentifier(spaceId),
                  let generation = parseCanonicalUInt64(obj["access_generation"]),
                  let sessionId = obj["check_session_id"] as? String, isValidIdentifier(sessionId) else {
                return nil
            }
            return SessionFrame(spaceId: spaceId, accessGeneration: generation, checkSessionId: sessionId)
        }
    }

    struct ReportItem: Equatable, Sendable {
        let itemId: String
        let contentVersion: String
        let checkSequence: UInt64
        let health: SharedSpaceBindingHealth
        let checkedAtMs: Int64
        let bindingFingerprint: String?

        fileprivate func toJSONObject() -> [String: Any]? {
            guard isValidIdentifier(itemId),
                  isValidIdentifier(contentVersion, maxBytes: 256),
                  checkSequence >= 1,
                  checkedAtMs >= 0, checkedAtMs <= Limits.maxTimestampMs else {
                return nil
            }
            var obj: [String: Any] = [
                "item_id": itemId,
                "content_version": contentVersion,
                "check_sequence": String(checkSequence),
                "health": health.rawValue,
                "checked_at_ms": checkedAtMs,
            ]
            if let fp = bindingFingerprint {
                guard isValidSha256HexLower(fp) else { return nil }
                obj["binding_fingerprint"] = fp
            }
            return obj
        }

        static func decode(_ obj: [String: Any]) -> ReportItem? {
            let allowedKeys: Set<String> = [
                "item_id", "content_version", "check_sequence",
                "health", "checked_at_ms", "binding_fingerprint",
            ]
            guard Set(obj.keys).isSubset(of: allowedKeys),
                  let itemId = obj["item_id"] as? String, isValidIdentifier(itemId),
                  let contentVersion = obj["content_version"] as? String,
                  isValidIdentifier(contentVersion, maxBytes: 256),
                  let checkSequence = parseCanonicalUInt64(obj["check_sequence"], minimum: 1),
                  let healthRaw = obj["health"] as? String,
                  let health = SharedSpaceBindingHealth(rawValue: healthRaw),
                  let checkedAtMs = parseTimestampMs(obj["checked_at_ms"]) else {
                return nil
            }
            let fp: String?
            if let rawFp = obj["binding_fingerprint"] {
                if rawFp is NSNull {
                    fp = nil
                } else if let str = rawFp as? String, isValidSha256HexLower(str) {
                    fp = str
                } else {
                    return nil
                }
            } else {
                fp = nil
            }
            return ReportItem(
                itemId: itemId,
                contentVersion: contentVersion,
                checkSequence: checkSequence,
                health: health,
                checkedAtMs: checkedAtMs,
                bindingFingerprint: fp
            )
        }
    }

    struct ReportFrame: Equatable, Sendable {
        let spaceId: String
        let accessGeneration: UInt64
        let checkSessionId: String
        let reports: [ReportItem]

        func encoded(maxBytes: Int = Limits.maxFrameBytes) -> Data? {
            guard isValidIdentifier(spaceId),
                  isValidIdentifier(checkSessionId),
                  !reports.isEmpty, reports.count <= Limits.maxReportItemsPerFrame else {
                return nil
            }
            var encodedItems: [[String: Any]] = []
            encodedItems.reserveCapacity(reports.count)
            for item in reports {
                guard let obj = item.toJSONObject() else { return nil }
                encodedItems.append(obj)
            }
            let limit = min(Limits.maxFrameBytes, maxBytes)
            return encodeJSONObject([
                "type": reportType,
                "file_status_version": Limits.protocolVersion,
                "space_id": spaceId,
                "access_generation": String(accessGeneration),
                "check_session_id": checkSessionId,
                "reports": encodedItems,
            ], maxBytes: limit)
        }

        static func decode(_ data: Data, maxBytes: Int = Limits.maxFrameBytes) -> ReportFrame? {
            guard let obj = decodeJSONObject(data, maxBytes: min(Limits.maxFrameBytes, maxBytes)) else {
                return nil
            }
            return decode(obj)
        }

        static func decode(_ obj: [String: Any]) -> ReportFrame? {
            guard obj.count == 6,
                  obj["type"] as? String == reportType,
                  parseVersion1(obj["file_status_version"]),
                  let spaceId = obj["space_id"] as? String, isValidIdentifier(spaceId),
                  let generation = parseCanonicalUInt64(obj["access_generation"]),
                  let sessionId = obj["check_session_id"] as? String, isValidIdentifier(sessionId),
                  let rawReports = obj["reports"] as? [[String: Any]],
                  !rawReports.isEmpty, rawReports.count <= Limits.maxReportItemsPerFrame else {
                return nil
            }
            var parsed: [ReportItem] = []
            parsed.reserveCapacity(rawReports.count)
            for raw in rawReports {
                guard let item = ReportItem.decode(raw) else { return nil }
                parsed.append(item)
            }
            return ReportFrame(
                spaceId: spaceId,
                accessGeneration: generation,
                checkSessionId: sessionId,
                reports: parsed
            )
        }
    }

    static func packReportFrames(
        spaceId: String,
        accessGeneration: UInt64,
        checkSessionId: String,
        reports: [ReportItem],
        maxFrameBytes: Int = Limits.maxFrameBytes
    ) -> [Data]? {
        guard isValidIdentifier(spaceId), isValidIdentifier(checkSessionId) else { return nil }
        if reports.isEmpty { return [] }
        let limit = min(Limits.maxFrameBytes, maxFrameBytes)
        var frames: [Data] = []
        var idx = 0
        while idx < reports.count {
            var batch: [ReportItem] = []
            var batchBytes = 0
            let headerBytes = (ReportFrame(
                spaceId: spaceId,
                accessGeneration: accessGeneration,
                checkSessionId: checkSessionId,
                reports: [reports[idx]]
            ).encoded(maxBytes: limit)?.count)
            guard headerBytes != nil else { return nil }
            let baseOverhead = encodeJSONObject([
                "type": reportType,
                "file_status_version": Limits.protocolVersion,
                "space_id": spaceId,
                "access_generation": String(accessGeneration),
                "check_session_id": checkSessionId,
                "reports": [],
            ], maxBytes: limit)?.count
            guard let baseOverhead else { return nil }

            while idx < reports.count && batch.count < Limits.maxReportItemsPerFrame {
                guard let itemObj = reports[idx].toJSONObject(),
                      let itemData = try? JSONSerialization.data(withJSONObject: itemObj, options: [.withoutEscapingSlashes]) else {
                    return nil
                }
                let comma = batch.isEmpty ? 0 : 1
                if baseOverhead + batchBytes + comma + itemData.count > limit {
                    guard !batch.isEmpty else { return nil }
                    break
                }
                batch.append(reports[idx])
                batchBytes += comma + itemData.count
                idx += 1
            }
            guard let frame = ReportFrame(
                spaceId: spaceId,
                accessGeneration: accessGeneration,
                checkSessionId: checkSessionId,
                reports: batch
            ).encoded(maxBytes: limit) else {
                return nil
            }
            frames.append(frame)
        }
        return frames
    }

    struct InvalidateItem: Equatable, Sendable {
        let itemId: String
        let minCheckSequence: UInt64

        fileprivate func toJSONObject() -> [String: Any]? {
            guard isValidIdentifier(itemId), minCheckSequence >= 1 else { return nil }
            return [
                "item_id": itemId,
                "min_check_sequence": String(minCheckSequence),
            ]
        }

        static func decode(_ obj: [String: Any]) -> InvalidateItem? {
            guard obj.count == 2,
                  let itemId = obj["item_id"] as? String, isValidIdentifier(itemId),
                  let minSeq = parseCanonicalUInt64(obj["min_check_sequence"], minimum: 1) else {
                return nil
            }
            return InvalidateItem(itemId: itemId, minCheckSequence: minSeq)
        }
    }

    static func packInvalidations(spaceId: String, accessGeneration: UInt64, checkSessionId: String,
                                  items: [InvalidateItem], maxBytes: Int) -> [Data]? {
        var frames: [Data] = []
        var start = 0
        while start < items.count {
            var count = min(items.count - start, Limits.maxReportItemsPerFrame)
            while count > 0 {
                let frame = InvalidateFrame(spaceId: spaceId, accessGeneration: accessGeneration,
                                            checkSessionId: checkSessionId,
                                            items: Array(items[start..<(start + count)]))
                if let data = frame.encoded(maxBytes: maxBytes) {
                    frames.append(data)
                    start += count
                    break
                }
                count /= 2
            }
            guard count > 0 else { return nil }
        }
        return frames
    }

    struct InvalidateFrame: Equatable, Sendable {
        let spaceId: String
        let accessGeneration: UInt64
        let checkSessionId: String
        let items: [InvalidateItem]

        func encoded(maxBytes: Int = Limits.maxInvalidateFrameBytes) -> Data? {
            guard isValidIdentifier(spaceId),
                  isValidIdentifier(checkSessionId),
                  !items.isEmpty, items.count <= Limits.maxReportItemsPerFrame else {
                return nil
            }
            var seen = Set<String>()
            var encodedItems: [[String: Any]] = []
            encodedItems.reserveCapacity(items.count)
            for item in items {
                guard seen.insert(item.itemId).inserted, let obj = item.toJSONObject() else { return nil }
                encodedItems.append(obj)
            }
            let limit = min(Limits.maxInvalidateFrameBytes, maxBytes)
            return encodeJSONObject([
                "type": invalidateType,
                "file_status_version": Limits.protocolVersion,
                "space_id": spaceId,
                "access_generation": String(accessGeneration),
                "check_session_id": checkSessionId,
                "items": encodedItems,
            ], maxBytes: limit)
        }

        static func decode(_ data: Data, maxBytes: Int = Limits.maxInvalidateFrameBytes) -> InvalidateFrame? {
            guard let obj = decodeJSONObject(data, maxBytes: min(Limits.maxInvalidateFrameBytes, maxBytes)) else {
                return nil
            }
            return decode(obj)
        }

        static func decode(_ obj: [String: Any]) -> InvalidateFrame? {
            guard obj.count == 6,
                  obj["type"] as? String == invalidateType,
                  parseVersion1(obj["file_status_version"]),
                  let spaceId = obj["space_id"] as? String, isValidIdentifier(spaceId),
                  let generation = parseCanonicalUInt64(obj["access_generation"]),
                  let sessionId = obj["check_session_id"] as? String, isValidIdentifier(sessionId),
                  let rawItems = obj["items"] as? [[String: Any]],
                  !rawItems.isEmpty, rawItems.count <= Limits.maxReportItemsPerFrame else {
                return nil
            }
            var seen = Set<String>()
            var parsed: [InvalidateItem] = []
            parsed.reserveCapacity(rawItems.count)
            for raw in rawItems {
                guard let item = InvalidateItem.decode(raw),
                      seen.insert(item.itemId).inserted else {
                    return nil
                }
                parsed.append(item)
            }
            return InvalidateFrame(
                spaceId: spaceId,
                accessGeneration: generation,
                checkSessionId: sessionId,
                items: parsed
            )
        }
    }

    struct PublicEntry: Equatable, Sendable {
        let itemId: String
        let contentVersion: String
        let effectiveAvailability: SpaceFileAvailability
        let verificationState: SpaceFileVerificationState
        let reason: SpaceFileAvailabilityReason
        let failedHealth: SharedSpaceBindingHealth?

        static func from(item: SpaceItem, resolution: SpaceFileAvailabilityResolution) -> PublicEntry? {
            guard item.kind == .file, resolution.reason != .notFileItem,
                  let eff = resolution.effectiveAvailability else {
                return nil
            }
            let cv = item.file?.contentVersion ?? ""
            let entry = PublicEntry(
                itemId: item.itemId,
                contentVersion: cv,
                effectiveAvailability: eff,
                verificationState: resolution.verificationState,
                reason: resolution.reason,
                failedHealth: resolution.verificationState == .failed ? resolution.failedHealth : nil
            )
            return entry.isValid ? entry : nil
        }

        var isValid: Bool {
            guard isValidIdentifier(itemId) else { return false }
            if reason == .missingFileMetadata {
                if !contentVersion.isEmpty && !isValidIdentifier(contentVersion, maxBytes: 256) {
                    return false
                }
            } else {
                guard isValidIdentifier(contentVersion, maxBytes: 256) else { return false }
            }
            switch reason {
            case .notFileItem:
                return false
            case .spaceClosed, .spaceExpired, .spacePaused, .requesterAccessDenied, .ownerAccessDenied:
                return effectiveAvailability == .accessDenied
                    && verificationState == .notApplicable
                    && failedHealth == nil
            case .itemDeleted, .missingFileMetadata, .unpublished:
                return effectiveAvailability == .unpublished
                    && verificationState == .notApplicable
                    && failedHealth == nil
            case .storedUnavailable:
                return effectiveAvailability != .available
                    && verificationState == .notApplicable
                    && failedHealth == nil
            case .organizerOffline:
                return effectiveAvailability == .organizerOffline
                    && verificationState == .notApplicable
                    && failedHealth == nil
            case .ownerOffline:
                return effectiveAvailability == .ownerOffline
                    && verificationState == .notApplicable
                    && failedHealth == nil
            case .verificationPending:
                return effectiveAvailability == .ownerOffline
                    && verificationState == .pending
                    && failedHealth == nil
            case .verificationFailed:
                guard let failedHealth, failedHealth != .available else { return false }
                return verificationState == .failed
                    && effectiveAvailability == failedHealth.asFileAvailability
            case .available:
                return effectiveAvailability == .available
                    && verificationState == .verified
                    && failedHealth == nil
            }
        }

        func toLiveStatus() -> SpaceLiveFileStatus {
            SpaceLiveFileStatus(
                itemId: itemId,
                contentVersion: contentVersion,
                effectiveAvailability: effectiveAvailability,
                verificationState: verificationState,
                failedHealth: failedHealth,
                reason: reason
            )
        }

        fileprivate func toJSONObject() -> [String: Any]? {
            guard isValid else { return nil }
            var obj: [String: Any] = [
                "item_id": itemId,
                "content_version": contentVersion,
                "effective_availability": effectiveAvailability.rawValue,
                "verification_state": verificationState.rawValue,
                "reason": reason.rawValue,
            ]
            if let failedHealth {
                obj["failed_health"] = failedHealth.rawValue
            }
            return obj
        }

        static func decode(_ obj: [String: Any]) -> PublicEntry? {
            let allowedKeys: Set<String> = [
                "item_id", "content_version", "effective_availability",
                "verification_state", "reason", "failed_health",
            ]
            guard Set(obj.keys).isSubset(of: allowedKeys),
                  let itemId = obj["item_id"] as? String,
                  let contentVersion = obj["content_version"] as? String,
                  let effRaw = obj["effective_availability"] as? String,
                  let eff = SpaceFileAvailability(rawValue: effRaw),
                  let stateRaw = obj["verification_state"] as? String,
                  let state = SpaceFileVerificationState(rawValue: stateRaw),
                  let reasonRaw = obj["reason"] as? String,
                  let reason = SpaceFileAvailabilityReason(rawValue: reasonRaw) else {
                return nil
            }
            let failedHealth: SharedSpaceBindingHealth?
            if let rawHealth = obj["failed_health"] {
                if rawHealth is NSNull {
                    failedHealth = nil
                } else if let str = rawHealth as? String,
                          let parsed = SharedSpaceBindingHealth(rawValue: str) {
                    failedHealth = parsed
                } else {
                    return nil
                }
            } else {
                failedHealth = nil
            }
            let entry = PublicEntry(
                itemId: itemId,
                contentVersion: contentVersion,
                effectiveAvailability: eff,
                verificationState: state,
                reason: reason,
                failedHealth: failedHealth
            )
            return entry.isValid ? entry : nil
        }
    }

    struct SnapshotFrame: Equatable, Sendable {
        let spaceId: String
        let accessGeneration: UInt64
        let snapshotId: UInt64
        let statusSeq: UInt64
        let pageIndex: Int
        let totalPages: Int
        let entries: [PublicEntry]

        func encoded(maxBytes: Int = Limits.maxFrameBytes) -> Data? {
            guard isValidIdentifier(spaceId),
                  snapshotId >= 1,
                  totalPages >= 1, totalPages <= Limits.maxSnapshotPages,
                  pageIndex >= 0, pageIndex < totalPages,
                  entries.count <= Limits.maxEntriesPerFrame else {
                return nil
            }
            var seen = Set<String>()
            var encodedEntries: [[String: Any]] = []
            encodedEntries.reserveCapacity(entries.count)
            for entry in entries {
                guard seen.insert(entry.itemId).inserted, let obj = entry.toJSONObject() else { return nil }
                encodedEntries.append(obj)
            }
            let limit = min(Limits.maxFrameBytes, maxBytes)
            return encodeJSONObject([
                "type": snapshotType,
                "file_status_version": Limits.protocolVersion,
                "space_id": spaceId,
                "access_generation": String(accessGeneration),
                "snapshot_id": String(snapshotId),
                "status_seq": String(statusSeq),
                "page_index": pageIndex,
                "total_pages": totalPages,
                "entries": encodedEntries,
            ], maxBytes: limit)
        }

        static func decode(_ data: Data, maxBytes: Int = Limits.maxFrameBytes) -> SnapshotFrame? {
            guard let obj = decodeJSONObject(data, maxBytes: min(Limits.maxFrameBytes, maxBytes)) else {
                return nil
            }
            return decode(obj)
        }

        static func decode(_ obj: [String: Any]) -> SnapshotFrame? {
            guard obj.count == 9,
                  obj["type"] as? String == snapshotType,
                  parseVersion1(obj["file_status_version"]),
                  let spaceId = obj["space_id"] as? String, isValidIdentifier(spaceId),
                  let generation = parseCanonicalUInt64(obj["access_generation"]),
                  let snapshotId = parseCanonicalUInt64(obj["snapshot_id"], minimum: 1),
                  let statusSeq = parseCanonicalUInt64(obj["status_seq"]),
                  let totalPages = parseNonNegativeInt(obj["total_pages"], max: Limits.maxSnapshotPages),
                  totalPages >= 1,
                  let pageIndex = parseNonNegativeInt(obj["page_index"], max: totalPages - 1),
                  let rawEntries = obj["entries"] as? [[String: Any]],
                  rawEntries.count <= Limits.maxEntriesPerFrame else {
                return nil
            }
            var seen = Set<String>()
            var parsed: [PublicEntry] = []
            parsed.reserveCapacity(rawEntries.count)
            for raw in rawEntries {
                guard let entry = PublicEntry.decode(raw),
                      seen.insert(entry.itemId).inserted else {
                    return nil
                }
                parsed.append(entry)
            }
            return SnapshotFrame(
                spaceId: spaceId,
                accessGeneration: generation,
                snapshotId: snapshotId,
                statusSeq: statusSeq,
                pageIndex: pageIndex,
                totalPages: totalPages,
                entries: parsed
            )
        }
    }

    struct DeltaFrame: Equatable, Sendable {
        let spaceId: String
        let accessGeneration: UInt64
        let baseStatusSeq: UInt64
        let statusSeq: UInt64
        let entries: [PublicEntry]
        let removedItemIds: [String]

        func encoded(maxBytes: Int = Limits.maxFrameBytes) -> Data? {
            guard isValidIdentifier(spaceId),
                  baseStatusSeq < UInt64.max,
                  statusSeq == baseStatusSeq + 1,
                  entries.count <= Limits.maxEntriesPerFrame,
                  removedItemIds.count <= Limits.maxRemovedIdsPerFrame,
                  !(entries.isEmpty && removedItemIds.isEmpty) else {
                return nil
            }
            var seenEntries = Set<String>()
            var encodedEntries: [[String: Any]] = []
            encodedEntries.reserveCapacity(entries.count)
            for entry in entries {
                guard seenEntries.insert(entry.itemId).inserted, let obj = entry.toJSONObject() else { return nil }
                encodedEntries.append(obj)
            }
            var seenRemoved = Set<String>()
            for removedId in removedItemIds {
                guard isValidIdentifier(removedId),
                      !seenEntries.contains(removedId),
                      seenRemoved.insert(removedId).inserted else {
                    return nil
                }
            }
            let limit = min(Limits.maxFrameBytes, maxBytes)
            return encodeJSONObject([
                "type": deltaType,
                "file_status_version": Limits.protocolVersion,
                "space_id": spaceId,
                "access_generation": String(accessGeneration),
                "base_status_seq": String(baseStatusSeq),
                "status_seq": String(statusSeq),
                "entries": encodedEntries,
                "removed_item_ids": removedItemIds,
            ], maxBytes: limit)
        }

        static func decode(_ data: Data, maxBytes: Int = Limits.maxFrameBytes) -> DeltaFrame? {
            guard let obj = decodeJSONObject(data, maxBytes: min(Limits.maxFrameBytes, maxBytes)) else {
                return nil
            }
            return decode(obj)
        }

        static func decode(_ obj: [String: Any]) -> DeltaFrame? {
            guard obj.count == 8,
                  obj["type"] as? String == deltaType,
                  parseVersion1(obj["file_status_version"]),
                  let spaceId = obj["space_id"] as? String, isValidIdentifier(spaceId),
                  let generation = parseCanonicalUInt64(obj["access_generation"]),
                  let baseSeq = parseCanonicalUInt64(obj["base_status_seq"]),
                  baseSeq < UInt64.max,
                  let statusSeq = parseCanonicalUInt64(obj["status_seq"]),
                  statusSeq == baseSeq + 1,
                  let rawEntries = obj["entries"] as? [[String: Any]],
                  let rawRemoved = obj["removed_item_ids"] as? [String],
                  rawEntries.count <= Limits.maxEntriesPerFrame,
                  rawRemoved.count <= Limits.maxRemovedIdsPerFrame,
                  !(rawEntries.isEmpty && rawRemoved.isEmpty) else {
                return nil
            }
            var seenEntries = Set<String>()
            var parsedEntries: [PublicEntry] = []
            parsedEntries.reserveCapacity(rawEntries.count)
            for raw in rawEntries {
                guard let entry = PublicEntry.decode(raw),
                      seenEntries.insert(entry.itemId).inserted else {
                    return nil
                }
                parsedEntries.append(entry)
            }
            var seenRemoved = Set<String>()
            for removedId in rawRemoved {
                guard isValidIdentifier(removedId),
                      !seenEntries.contains(removedId),
                      seenRemoved.insert(removedId).inserted else {
                    return nil
                }
            }
            return DeltaFrame(
                spaceId: spaceId,
                accessGeneration: generation,
                baseStatusSeq: baseSeq,
                statusSeq: statusSeq,
                entries: parsedEntries,
                removedItemIds: rawRemoved
            )
        }
    }

    // MARK: - Byte-Budgeted Pagination Helpers

    static func computeSnapshotPageRanges(
        spaceId: String,
        accessGeneration: UInt64,
        snapshotId: UInt64,
        statusSeq: UInt64,
        entries: [PublicEntry],
        maxFrameBytes: Int = Limits.maxFrameBytes
    ) -> [Range<Int>]? {
        guard isValidIdentifier(spaceId), snapshotId >= 1,
              entries.count <= Limits.maxTotalSnapshotEntries else {
            return nil
        }
        if entries.isEmpty { return [0..<0] }
        let limit = min(Limits.maxFrameBytes, maxFrameBytes)
        // Reserve worst-case digits for page_index and total_pages (max 1000).
        guard let baseOverhead = encodeJSONObject([
            "type": snapshotType,
            "file_status_version": Limits.protocolVersion,
            "space_id": spaceId,
            "access_generation": String(accessGeneration),
            "snapshot_id": String(snapshotId),
            "status_seq": String(statusSeq),
            "page_index": 999,
            "total_pages": 1000,
            "entries": [],
        ], maxBytes: limit)?.count else {
            return nil
        }
        var ranges: [Range<Int>] = []
        var cursor = 0
        while cursor < entries.count {
            let start = cursor
            var used = baseOverhead
            var count = 0
            while cursor < entries.count && count < Limits.maxEntriesPerFrame {
                guard let obj = entries[cursor].toJSONObject(),
                      let rowData = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else {
                    return nil
                }
                let comma = count == 0 ? 0 : 1
                if used + comma + rowData.count > limit {
                    guard count > 0 else { return nil }
                    break
                }
                used += comma + rowData.count
                cursor += 1
                count += 1
            }
            ranges.append(start..<cursor)
            if ranges.count > Limits.maxSnapshotPages { return nil }
        }
        return ranges
    }

    static func buildDeltaFrames(
        spaceId: String,
        accessGeneration: UInt64,
        startSeq: UInt64,
        entries: [PublicEntry],
        removedItemIds: [String],
        maxFrameBytes: Int = Limits.maxFrameBytes
    ) -> (frames: [Data], endSeq: UInt64)? {
        if entries.isEmpty && removedItemIds.isEmpty {
            return ([], startSeq)
        }
        let limit = min(Limits.maxFrameBytes, maxFrameBytes)
        var frames: [Data] = []
        var currentSeq = startSeq
        var entryIdx = 0
        var remIdx = 0

        while entryIdx < entries.count || remIdx < removedItemIds.count {
            guard currentSeq < UInt64.max else { return nil }
            let nextSeq = currentSeq + 1
            guard let baseOverhead = encodeJSONObject([
                "type": deltaType,
                "file_status_version": Limits.protocolVersion,
                "space_id": spaceId,
                "access_generation": String(accessGeneration),
                "base_status_seq": String(currentSeq),
                "status_seq": String(nextSeq),
                "entries": [],
                "removed_item_ids": [],
            ], maxBytes: limit)?.count else {
                return nil
            }
            var used = baseOverhead
            var batchEntries: [PublicEntry] = []
            var batchRemoved: [String] = []
            var entryIds = Set<String>()

            while entryIdx < entries.count && batchEntries.count < Limits.maxEntriesPerFrame {
                let entry = entries[entryIdx]
                guard let obj = entry.toJSONObject(),
                      let rowData = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else {
                    return nil
                }
                let comma = batchEntries.isEmpty ? 0 : 1
                if used + comma + rowData.count > limit {
                    guard !batchEntries.isEmpty else { return nil }
                    break
                }
                used += comma + rowData.count
                batchEntries.append(entry)
                entryIds.insert(entry.itemId)
                entryIdx += 1
            }

            while remIdx < removedItemIds.count && batchRemoved.count < Limits.maxRemovedIdsPerFrame {
                let id = removedItemIds[remIdx]
                guard isValidIdentifier(id),
                      !entryIds.contains(id),
                      let idData = try? JSONSerialization.data(withJSONObject: id, options: [.withoutEscapingSlashes]) else {
                    return nil
                }
                let comma = batchRemoved.isEmpty ? 0 : 1
                if used + comma + idData.count > limit {
                    guard !(batchEntries.isEmpty && batchRemoved.isEmpty) else { return nil }
                    break
                }
                used += comma + idData.count
                batchRemoved.append(id)
                remIdx += 1
            }

            guard let data = DeltaFrame(
                spaceId: spaceId,
                accessGeneration: accessGeneration,
                baseStatusSeq: currentSeq,
                statusSeq: nextSeq,
                entries: batchEntries,
                removedItemIds: batchRemoved
            ).encoded(maxBytes: limit) else {
                return nil
            }
            frames.append(data)
            currentSeq = nextSeq
        }
        return (frames, currentSeq)
    }

    // MARK: - Bounded Async Verification Runner

    static func runBoundedVerifications<Item: Sendable, Result: Sendable>(
        items: [Item],
        maxConcurrency: Int = Limits.maxConcurrentOwnerVerifications,
        operation: @escaping @Sendable (Item) async -> Result
    ) async -> [Result] {
        guard !items.isEmpty else { return [] }
        let cap = max(1, min(maxConcurrency, items.count))
        var results: [Result] = []
        results.reserveCapacity(items.count)
        await withTaskGroup(of: Result.self) { group in
            var nextIdx = 0
            for _ in 0..<cap {
                if Task.isCancelled { break }
                let item = items[nextIdx]
                nextIdx += 1
                group.addTask { await operation(item) }
            }
            while let result = await group.next() {
                results.append(result)
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if nextIdx < items.count {
                    let item = items[nextIdx]
                    nextIdx += 1
                    group.addTask { await operation(item) }
                }
            }
        }
        return results
    }

    // MARK: - Subscriber State Machine

    enum ApplyResult: Equatable, Sendable {
        case ignored
        case incomplete
        case completed(SpaceFileStatusEvent)
        case needsResync
    }

    struct ClientStore: Sendable {
        private struct SnapshotDraft: Sendable {
            let snapshotId: UInt64
            let statusSeq: UInt64
            let accessGeneration: UInt64
            let totalPages: Int
            var nextPageIndex: Int
            var entries: [String: PublicEntry]
        }

        private let expectedSpaceId: String
        private(set) var organizerOnline: Bool = false
        private(set) var activeGeneration: UInt64?
        private(set) var lastSnapshotId: UInt64 = 0
        private(set) var appliedStatusSeq: UInt64?
        private(set) var hasCompleteSnapshot: Bool = false
        private var statusesByItemId: [String: SpaceLiveFileStatus] = [:]
        private var catalogFileVersions: [String: String] = [:]
        private var draft: SnapshotDraft?
        private var pendingDeltas: [DeltaFrame] = []

        init(expectedSpaceId: String) {
            self.expectedSpaceId = expectedSpaceId
        }

        mutating func beginGeneration(_ generation: UInt64, catalogFileVersions: [String: String]) -> SpaceFileStatusEvent? {
            if let activeGeneration, generation < activeGeneration { return nil }
            self.catalogFileVersions = catalogFileVersions
            if generation == activeGeneration { return nil }
            activeGeneration = generation
            organizerOnline = true
            lastSnapshotId = 0
            appliedStatusSeq = nil
            hasCompleteSnapshot = false
            draft = nil
            pendingDeltas.removeAll()
            let hadStatuses = !statusesByItemId.isEmpty
            statusesByItemId.removeAll()
            return hadStatuses ? .cleared(reason: .ownerOffline) : nil
        }

        mutating func reset(reason: SpaceFileAvailabilityReason = .organizerOffline) -> SpaceFileStatusEvent? {
            let hadState = !statusesByItemId.isEmpty || hasCompleteSnapshot || draft != nil || organizerOnline
            organizerOnline = false
            activeGeneration = nil
            lastSnapshotId = 0
            appliedStatusSeq = nil
            hasCompleteSnapshot = false
            statusesByItemId.removeAll()
            catalogFileVersions.removeAll()
            draft = nil
            pendingDeltas.removeAll()
            return hadState ? .cleared(reason: reason) : nil
        }

        mutating func discardForResync() {
            // Preserve generation and sequence floors while hiding unconfirmed state.
            hasCompleteSnapshot = false
            statusesByItemId.removeAll()
            draft = nil
            pendingDeltas.removeAll()
        }

        mutating func applySnapshotPage(_ frame: SnapshotFrame) -> ApplyResult {
            guard frame.spaceId == expectedSpaceId,
                  let activeGen = activeGeneration,
                  frame.accessGeneration == activeGen else {
                return .ignored
            }
            if let seq = appliedStatusSeq, frame.statusSeq < seq { return .ignored }
            if frame.snapshotId < lastSnapshotId {
                return .ignored
            }
            if frame.snapshotId == lastSnapshotId && hasCompleteSnapshot {
                return .ignored
            }
            if let currentDraft = draft {
                if frame.snapshotId < currentDraft.snapshotId {
                    return .ignored
                }
                if frame.snapshotId > currentDraft.snapshotId {
                    guard frame.pageIndex == 0 else {
                        draft = nil
                        pendingDeltas.removeAll()
                        return .needsResync
                    }
                    draft = nil
                    pendingDeltas.removeAll()
                } else {
                    guard frame.statusSeq == currentDraft.statusSeq,
                          frame.totalPages == currentDraft.totalPages,
                          frame.pageIndex == currentDraft.nextPageIndex else {
                        draft = nil
                        pendingDeltas.removeAll()
                        return .needsResync
                    }
                }
            } else {
                guard frame.pageIndex == 0 else {
                    return .needsResync
                }
            }

            if draft == nil {
                draft = SnapshotDraft(
                    snapshotId: frame.snapshotId,
                    statusSeq: frame.statusSeq,
                    accessGeneration: frame.accessGeneration,
                    totalPages: frame.totalPages,
                    nextPageIndex: 0,
                    entries: [:]
                )
            }
            guard var d = draft else { return .needsResync }
            if d.entries.count + frame.entries.count > Limits.maxTotalSnapshotEntries {
                draft = nil
                pendingDeltas.removeAll()
                return .needsResync
            }
            for entry in frame.entries {
                guard d.entries[entry.itemId] == nil else {
                    draft = nil
                    pendingDeltas.removeAll()
                    return .needsResync
                }
                d.entries[entry.itemId] = entry
            }
            d.nextPageIndex += 1

            if d.nextPageIndex < d.totalPages {
                draft = d
                return .incomplete
            }

            // Snapshot complete.
            draft = nil
            organizerOnline = true
            lastSnapshotId = d.snapshotId
            appliedStatusSeq = d.statusSeq
            hasCompleteSnapshot = true
            var nextMap: [String: SpaceLiveFileStatus] = [:]
            nextMap.reserveCapacity(d.entries.count)
            for (itemId, entry) in d.entries {
                nextMap[itemId] = entry.toLiveStatus()
            }
            statusesByItemId = nextMap

            // Drain any buffered deltas strictly newer than the snapshot's status_seq.
            if !pendingDeltas.isEmpty {
                let sorted = pendingDeltas.sorted { $0.statusSeq < $1.statusSeq }
                pendingDeltas.removeAll()
                for delta in sorted {
                    guard let seq = appliedStatusSeq else { break }
                    if delta.statusSeq <= seq {
                        continue
                    }
                    guard delta.baseStatusSeq == seq else {
                        return .needsResync
                    }
                    applyDeltaLocked(delta)
                }
            }

            return .completed(.snapshot(
                statusesByItemId,
                accessGeneration: d.accessGeneration,
                statusSeq: appliedStatusSeq ?? d.statusSeq
            ))
        }

        mutating func applyDelta(_ frame: DeltaFrame) -> ApplyResult {
            guard frame.spaceId == expectedSpaceId,
                  let activeGen = activeGeneration,
                  frame.accessGeneration == activeGen else {
                return .ignored
            }
            if let d = draft {
                if frame.statusSeq <= d.statusSeq {
                    return .ignored
                }
                if pendingDeltas.contains(where: { $0.statusSeq == frame.statusSeq }) {
                    return .ignored
                }
                if pendingDeltas.count >= Limits.maxGuestPendingDeltas {
                    draft = nil
                    pendingDeltas.removeAll()
                    return .needsResync
                }
                pendingDeltas.append(frame)
                return .incomplete
            }
            guard hasCompleteSnapshot, let currentSeq = appliedStatusSeq else {
                if pendingDeltas.count >= Limits.maxGuestPendingDeltas {
                    pendingDeltas.removeAll()
                    return .needsResync
                }
                if !pendingDeltas.contains(where: { $0.statusSeq == frame.statusSeq }) {
                    pendingDeltas.append(frame)
                }
                return .incomplete
            }
            if frame.statusSeq <= currentSeq {
                return .ignored
            }
            guard frame.baseStatusSeq == currentSeq else {
                return .needsResync
            }
            let event = applyDeltaLocked(frame)
            return .completed(event)
        }

        @discardableResult
        private mutating func applyDeltaLocked(_ frame: DeltaFrame) -> SpaceFileStatusEvent {
            var changed: [SpaceLiveFileStatus] = []
            changed.reserveCapacity(frame.entries.count)
            for entry in frame.entries {
                let status = entry.toLiveStatus()
                statusesByItemId[entry.itemId] = status
                changed.append(status)
            }
            for removedId in frame.removedItemIds {
                statusesByItemId.removeValue(forKey: removedId)
            }
            appliedStatusSeq = frame.statusSeq
            return .updated(
                changed: changed,
                removedItemIds: frame.removedItemIds,
                accessGeneration: frame.accessGeneration,
                statusSeq: frame.statusSeq
            )
        }

        func status(for itemId: String, expectedContentVersion: String? = nil) -> SpaceLiveFileStatus? {
            guard organizerOnline, hasCompleteSnapshot,
                  let live = statusesByItemId[itemId] else {
                return nil
            }
            let requiredVersion = expectedContentVersion ?? catalogFileVersions[itemId]
            if let requiredVersion,
               live.reason != .missingFileMetadata,
               live.contentVersion != requiredVersion {
                return SpaceLiveFileStatus(
                    itemId: itemId,
                    contentVersion: requiredVersion,
                    effectiveAvailability: .ownerOffline,
                    verificationState: .pending,
                    failedHealth: nil,
                    reason: .verificationPending
                )
            }
            return live
        }

        func allStatuses() -> [String: SpaceLiveFileStatus] {
            guard organizerOnline, hasCompleteSnapshot else { return [:] }
            return statusesByItemId
        }
    }
}
