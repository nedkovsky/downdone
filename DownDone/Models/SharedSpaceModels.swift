import Foundation

/// Fixed protocol, schema, rate, and payload limits for Shared Spaces v1.
/// Must remain identical to `SPACE_LIMITS` in `windows/crates/downdone-core/src/spaces/limits.rs`.
struct SharedSpaceLimits: Codable, Equatable, Sendable {
    static let current = SharedSpaceLimits(
        protocolVersion: 1,
        schemaVersion: 1,
        defaultBoardLifetimeSeconds: 86_400,
        minBoardLifetimeSeconds: 3_600,
        maxBoardLifetimeSeconds: 604_800,
        transferLeaseTTLSeconds: 120,
        presenceTimeoutSeconds: 30,
        maxParticipants: 32,
        maxConcurrentTransfersPerPeer: 2,
        maxConcurrentTransfersTotal: 6,
        maxItemsPerSpace: 20_000,
        snapshotPageSize: 250,
        maxSnapshotPageBytes: 524_288,
        maxMessageBytes: 262_144,
        maxNoteBytes: 32_768,
        maxTitleBytes: 256,
        maxURLBytes: 2_048,
        maxDeviceNameBytes: 128,
        maxThumbnailBytes: 131_072,
        maxThumbnailSidePx: 320,
        maxOpLogEntries: 50_000,
        inviteRateLimitWindowSeconds: 60,
        inviteRateLimitMaxAttempts: 10
    )

    let protocolVersion: Int
    let schemaVersion: Int
    let defaultBoardLifetimeSeconds: Int64
    let minBoardLifetimeSeconds: Int64
    let maxBoardLifetimeSeconds: Int64
    let transferLeaseTTLSeconds: Int64
    let presenceTimeoutSeconds: Int64
    let maxParticipants: Int
    let maxConcurrentTransfersPerPeer: Int
    let maxConcurrentTransfersTotal: Int
    let maxItemsPerSpace: Int
    let snapshotPageSize: Int
    let maxSnapshotPageBytes: Int
    let maxMessageBytes: Int
    let maxNoteBytes: Int
    let maxTitleBytes: Int
    let maxURLBytes: Int
    let maxDeviceNameBytes: Int
    let maxThumbnailBytes: Int
    let maxThumbnailSidePx: Int
    let maxOpLogEntries: Int
    let inviteRateLimitWindowSeconds: Int64
    let inviteRateLimitMaxAttempts: Int

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case schemaVersion = "schema_version"
        case defaultBoardLifetimeSeconds = "default_board_lifetime_seconds"
        case minBoardLifetimeSeconds = "min_board_lifetime_seconds"
        case maxBoardLifetimeSeconds = "max_board_lifetime_seconds"
        case transferLeaseTTLSeconds = "transfer_lease_ttl_seconds"
        case presenceTimeoutSeconds = "presence_timeout_seconds"
        case maxParticipants = "max_participants"
        case maxConcurrentTransfersPerPeer = "max_concurrent_transfers_per_peer"
        case maxConcurrentTransfersTotal = "max_concurrent_transfers_total"
        case maxItemsPerSpace = "max_items_per_space"
        case snapshotPageSize = "snapshot_page_size"
        case maxSnapshotPageBytes = "max_snapshot_page_bytes"
        case maxMessageBytes = "max_message_bytes"
        case maxNoteBytes = "max_note_bytes"
        case maxTitleBytes = "max_title_bytes"
        case maxURLBytes = "max_url_bytes"
        case maxDeviceNameBytes = "max_device_name_bytes"
        case maxThumbnailBytes = "max_thumbnail_bytes"
        case maxThumbnailSidePx = "max_thumbnail_side_px"
        case maxOpLogEntries = "max_op_log_entries"
        case inviteRateLimitWindowSeconds = "invite_rate_limit_window_seconds"
        case inviteRateLimitMaxAttempts = "invite_rate_limit_max_attempts"
    }
}

enum SpaceMode: String, Codable, Equatable, Sendable, CaseIterable {
    case folder
    case board
}

enum SpaceViewMode: String, Codable, Equatable, Sendable, CaseIterable {
    case list
    case board
}

enum SpaceState: String, Codable, Equatable, Sendable, CaseIterable {
    case active
    case paused
    case expired
    case closed
}

enum SpaceRole: String, Codable, Equatable, Sendable, CaseIterable {
    case organizer
    case member
    case viewer
}

enum MembershipStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case pending
    case approved
    case revoked
    case left
}

enum SpaceItemKind: String, Codable, Equatable, Sendable, CaseIterable {
    case file
    case folder
    case note
    case link
    case reference
}

enum SpaceFileAvailability: String, Codable, Equatable, Sendable, CaseIterable {
    case available
    case ownerOffline = "owner_offline"
    case organizerOffline = "organizer_offline"
    case volumeDisconnected = "volume_disconnected"
    case fileMoved = "file_moved"
    case versionChanged = "version_changed"
    case accessDenied = "access_denied"
    case unpublished
}

enum SpaceOperationAction: String, Codable, Equatable, Sendable, CaseIterable {
    case createItem = "create_item"
    case updateNote = "update_note"
    case updateLink = "update_link"
    case moveItem = "move_item"
    case renameItem = "rename_item"
    case unpublishItem = "unpublish_item"
    case deleteItem = "delete_item"
    case updateFileState = "update_file_state"
    case updateFileVersion = "update_file_version"
    case createZone = "create_zone"
    case renameZone = "rename_zone"
    case moveZone = "move_zone"
    case dissolveZone = "dissolve_zone"
    case putItemInZone = "put_item_in_zone"
    case transferItemZone = "transfer_item_zone"
    case extractItemFromZone = "extract_item_from_zone"
    case moveCanvasItem = "move_canvas_item"
    case setMemberRole = "set_member_role"
    case revokeMember = "revoke_member"
    case saveSpace = "save_space"
    case extendExpiry = "extend_expiry"
    case closeSpace = "close_space"
}

struct SpaceBoardPosition: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let zIndex: Int

    enum CodingKeys: String, CodingKey {
        case x
        case y
        case width
        case height
        case zIndex = "z_index"
    }
}

extension SpaceBoardPosition {
    static func grid(at index: Int) -> Self {
        Self(x: Double(40 + (index % 4) * 260), y: Double(40 + (index / 4) * 190),
             width: 240, height: 160, zIndex: index + 1)
    }

    var isValidCanvasFrame: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite && width > 0 && height > 0
    }
}

struct SpaceCanvasPoint: Codable, Equatable, Sendable {
    let x: Double
    let y: Double

    var isValidCanvasPoint: Bool {
        x.isFinite && y.isFinite
    }
}

struct SpaceCanvasItemPlacement: Codable, Equatable, Sendable {
    let zoneId: String?
    let localPosition: SpaceBoardPosition
    let worldPosition: SpaceBoardPosition
    let itemRevision: UInt64

    enum CodingKeys: String, CodingKey {
        case zoneId = "zone_id"
        case localPosition = "local_position"
        case worldPosition = "world_position"
        case itemRevision = "item_revision"
    }
}

enum SpaceCanvasError: Error, Equatable, Sendable {
    case unsupportedCanvasVersion(Int)
    case invalidCanvas(String)
    case invalidGeometry(String)
    case validation(SharedSpaceValidationError)
    case zoneLimitExceeded
    case duplicateZoneId(String)
    case zoneNotFound(String)
    case itemNotFound(String)
    case itemDeleted(String)
    case itemAlreadyInZone(String)
    case itemNotInZone(String)
    case zoneMembershipMismatch(expected: String, actual: String)
    case sameZoneTransfer(String)
    case revisionOverflow
}

/// A zone is a layout container, independent of the file hierarchy. Zones cannot nest.
struct SpaceCanvasZone: Codable, Equatable, Sendable {
    let zoneId: String
    var title: String
    let authorDeviceId: String
    var revision: UInt64
    var boardPosition: SpaceBoardPosition

    enum CodingKeys: String, CodingKey {
        case zoneId = "zone_id"
        case title
        case authorDeviceId = "author_device_id"
        case revision
        case boardPosition = "board_position"
    }
}

struct SpaceCanvasLayout: Codable, Equatable, Sendable {
    let schemaVersion: Int
    var zones: [SpaceCanvasZone]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case zones
    }
}

struct SharedSpace: Codable, Equatable, Sendable {
    let spaceId: String
    var title: String
    let organizerDeviceId: String
    var mode: SpaceMode
    var preferredView: SpaceViewMode
    var state: SpaceState
    var manualApproval: Bool? = nil
    let createdAtMs: Int64
    var expiresAtMs: Int64?
    var catalogRevision: UInt64
    var accessGeneration: UInt64
    var lastSyncedAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"
        case title
        case organizerDeviceId = "organizer_device_id"
        case mode
        case preferredView = "preferred_view"
        case state
        case manualApproval = "manual_approval"
        case createdAtMs = "created_at_ms"
        case expiresAtMs = "expires_at_ms"
        case catalogRevision = "catalog_revision"
        case accessGeneration = "access_generation"
        case lastSyncedAtMs = "last_synced_at_ms"
    }
}

struct SpaceDeviceMember: Codable, Equatable, Sendable {
    let deviceId: String
    let publicKeyB64: String
    var displayName: String
    var deviceLabel: String?
    var role: SpaceRole
    var status: MembershipStatus
    var isTemporaryGuest: Bool
    var joinedAtMs: Int64
    var lastSeenAtMs: Int64
    var accessGeneration: UInt64

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case publicKeyB64 = "public_key_b64"
        case displayName = "display_name"
        case deviceLabel = "device_label"
        case role
        case status
        case isTemporaryGuest = "is_temporary_guest"
        case joinedAtMs = "joined_at_ms"
        case lastSeenAtMs = "last_seen_at_ms"
        case accessGeneration = "access_generation"
    }
}

struct SpaceFileMetadata: Codable, Equatable, Sendable {
    let sourceDeviceId: String
    var displayName: String
    var relativePath: String
    var sizeBytes: UInt64
    var mimeType: String
    var contentVersion: String
    var sha256Hex: String?
    var availability: SpaceFileAvailability
    var thumbnailRef: String?
    var thumbnailWidth: UInt32?
    var thumbnailHeight: UInt32?
    var thumbnailBytes: UInt?

    enum CodingKeys: String, CodingKey {
        case sourceDeviceId = "source_device_id"
        case displayName = "display_name"
        case relativePath = "relative_path"
        case sizeBytes = "size_bytes"
        case mimeType = "mime_type"
        case contentVersion = "content_version"
        case sha256Hex = "sha256_hex"
        case availability
        case thumbnailRef = "thumbnail_ref"
        case thumbnailWidth = "thumbnail_width"
        case thumbnailHeight = "thumbnail_height"
        case thumbnailBytes = "thumbnail_bytes"
    }
}

struct SpaceItem: Codable, Equatable, Sendable {
    let itemId: String
    let spaceId: String
    let kind: SpaceItemKind
    let authorDeviceId: String
    var parentFolderId: String?
    var title: String
    var noteText: String?
    var linkURL: String?
    var file: SpaceFileMetadata?
    /// Position is relative to the zone origin when zoneId is present.
    var boardPosition: SpaceBoardPosition?
    var zoneId: String? = nil
    var revision: UInt64
    var createdAtMs: Int64
    var updatedAtMs: Int64
    var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case itemId = "item_id"
        case spaceId = "space_id"
        case kind
        case authorDeviceId = "author_device_id"
        case parentFolderId = "parent_folder_id"
        case title
        case noteText = "note_text"
        case linkURL = "link_url"
        case file
        case boardPosition = "board_position"
        case zoneId = "zone_id"
        case revision
        case createdAtMs = "created_at_ms"
        case updatedAtMs = "updated_at_ms"
        case deleted
    }
}

/// Private owner-only binding to the local file/volume. Must NEVER be included in shared
/// catalog snapshots, operations, or network messages.
struct SpaceLocalFileBinding: Codable, Equatable, Sendable {
    let itemId: String
    let spaceId: String
    var localPath: String
    var volumeIdentifier: String
    var volumeName: String
    var expectedSizeBytes: UInt64
    var expectedModifiedAtMs: Int64
    var verifiedContentVersion: String
    var verifiedSha256Hex: String? = nil
    var bookmarkB64: String?
    var readable: Bool
    var lastCheckedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case itemId = "item_id"
        case spaceId = "space_id"
        case localPath = "local_path"
        case volumeIdentifier = "volume_identifier"
        case volumeName = "volume_name"
        case expectedSizeBytes = "expected_size_bytes"
        case expectedModifiedAtMs = "expected_modified_at_ms"
        case verifiedContentVersion = "verified_content_version"
        case verifiedSha256Hex = "verified_sha256_hex"
        case bookmarkB64 = "bookmark_b64"
        case readable
        case lastCheckedAtMs = "last_checked_at_ms"
    }
}

struct SpaceOperation: Codable, Equatable, Sendable {
    let opId: String
    let spaceId: String
    var sequence: UInt64?
    let authorDeviceId: String
    let baseItemRevision: UInt64
    let action: SpaceOperationAction
    let targetItemId: String?
    let accessGeneration: UInt64
    let createdAtMs: Int64
    let payloadJson: String
    var signatureB64: String

    enum CodingKeys: String, CodingKey {
        case opId = "op_id"
        case spaceId = "space_id"
        case sequence
        case authorDeviceId = "author_device_id"
        case baseItemRevision = "base_item_revision"
        case action
        case targetItemId = "target_item_id"
        case accessGeneration = "access_generation"
        case createdAtMs = "created_at_ms"
        case payloadJson = "payload_json"
        case signatureB64 = "signature_b64"
    }
}

struct SpaceTransferGrant: Codable, Equatable, Sendable {
    let grantId: String
    let spaceId: String
    let accessGeneration: UInt64
    let organizerDeviceId: String
    let requesterDeviceId: String
    let ownerDeviceId: String
    let itemId: String
    let contentVersion: String
    let transferId: String
    let issuedAtMs: Int64
    let expiresAtMs: Int64
    var signatureB64: String

    enum CodingKeys: String, CodingKey {
        case grantId = "grant_id"
        case spaceId = "space_id"
        case accessGeneration = "access_generation"
        case organizerDeviceId = "organizer_device_id"
        case requesterDeviceId = "requester_device_id"
        case ownerDeviceId = "owner_device_id"
        case itemId = "item_id"
        case contentVersion = "content_version"
        case transferId = "transfer_id"
        case issuedAtMs = "issued_at_ms"
        case expiresAtMs = "expires_at_ms"
        case signatureB64 = "signature_b64"
    }
}

struct SpaceInviteRecord: Codable, Equatable, Sendable {
    let inviteId: String
    let spaceId: String
    let defaultRole: SpaceRole
    let createdAtMs: Int64
    var expiresAtMs: Int64?
    var revoked: Bool

    enum CodingKeys: String, CodingKey {
        case inviteId = "invite_id"
        case spaceId = "space_id"
        case defaultRole = "default_role"
        case createdAtMs = "created_at_ms"
        case expiresAtMs = "expires_at_ms"
        case revoked
    }
}

struct SpaceSnapshotPage: Codable, Equatable, Sendable {
    let protocolVersion: Int
    let space: SharedSpace
    let members: [SpaceDeviceMember]
    let pageIndex: Int
    let totalPages: Int
    let snapshotSequence: UInt64?
    let canvas: SpaceCanvasLayout?
    let items: [SpaceItem]

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case space
        case members
        case pageIndex = "page_index"
        case totalPages = "total_pages"
        case snapshotSequence = "snapshot_sequence"
        case canvas
        case items
    }

    init(
        protocolVersion: Int,
        space: SharedSpace,
        members: [SpaceDeviceMember],
        pageIndex: Int,
        totalPages: Int,
        snapshotSequence: UInt64? = nil,
        canvas: SpaceCanvasLayout? = nil,
        items: [SpaceItem]
    ) {
        self.protocolVersion = protocolVersion
        self.space = space
        self.members = members
        self.pageIndex = pageIndex
        self.totalPages = totalPages
        self.snapshotSequence = snapshotSequence
        self.canvas = canvas
        self.items = items
    }
}

struct SpaceClosedTombstone: Codable, Equatable, Sendable {
    let spaceId: String
    let closedAtMs: Int64
    let accessGeneration: UInt64
    let reason: String

    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"
        case closedAtMs = "closed_at_ms"
        case accessGeneration = "access_generation"
        case reason
    }
}

enum SharedSpaceValidationError: Error, Equatable, Sendable {
    case emptyField(String)
    case fieldTooLong(field: String, bytes: Int, maxBytes: Int)
    case forbiddenCharacter(String)
    case invalidScheme(String)
    case unsafeRelativePath(String)
    case invalidLifetime(Int64)
}

enum SharedSpaceValidator {
    static func validateIdentifier(_ value: String, field: String, maxBytes: Int = 128) throws {
        guard !value.isEmpty else {
            throw SharedSpaceValidationError.emptyField(field)
        }
        let utf8Count = value.utf8.count
        guard utf8Count <= maxBytes else {
            throw SharedSpaceValidationError.fieldTooLong(field: field, bytes: utf8Count, maxBytes: maxBytes)
        }
        for scalar in value.unicodeScalars {
            if scalar == "|" || scalar == "\0" || scalar.value < 0x20 || scalar.value == 0x7f {
                throw SharedSpaceValidationError.forbiddenCharacter(field)
            }
        }
    }

    static func validateTitle(_ title: String, limits: SharedSpaceLimits = .current) throws -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SharedSpaceValidationError.emptyField("title")
        }
        let bytes = trimmed.utf8.count
        guard bytes <= limits.maxTitleBytes else {
            throw SharedSpaceValidationError.fieldTooLong(field: "title", bytes: bytes, maxBytes: limits.maxTitleBytes)
        }
        for scalar in trimmed.unicodeScalars {
            if scalar == "\0" || (scalar.value < 0x20 && scalar != "\t") {
                throw SharedSpaceValidationError.forbiddenCharacter("title")
            }
        }
        return trimmed
    }

    static func validateDeviceName(_ name: String, limits: SharedSpaceLimits = .current) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SharedSpaceValidationError.emptyField("display_name")
        }
        let bytes = trimmed.utf8.count
        guard bytes <= limits.maxDeviceNameBytes else {
            throw SharedSpaceValidationError.fieldTooLong(field: "display_name", bytes: bytes, maxBytes: limits.maxDeviceNameBytes)
        }
        for scalar in trimmed.unicodeScalars {
            if scalar == "\0" || scalar.value < 0x20 {
                throw SharedSpaceValidationError.forbiddenCharacter("display_name")
            }
        }
        return trimmed
    }

    static func validateNoteText(_ note: String, limits: SharedSpaceLimits = .current) throws {
        let bytes = note.utf8.count
        guard bytes <= limits.maxNoteBytes else {
            throw SharedSpaceValidationError.fieldTooLong(field: "note_text", bytes: bytes, maxBytes: limits.maxNoteBytes)
        }
        if note.unicodeScalars.contains("\0") {
            throw SharedSpaceValidationError.forbiddenCharacter("note_text")
        }
    }

    static func validateLinkURL(_ rawURL: String, limits: SharedSpaceLimits = .current) throws -> URL {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SharedSpaceValidationError.emptyField("link_url")
        }
        let bytes = trimmed.utf8.count
        guard bytes <= limits.maxURLBytes else {
            throw SharedSpaceValidationError.fieldTooLong(field: "link_url", bytes: bytes, maxBytes: limits.maxURLBytes)
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            throw SharedSpaceValidationError.invalidScheme(trimmed)
        }
        return url
    }

    static func validateRelativePath(_ relPath: String) throws {
        guard !relPath.isEmpty else {
            throw SharedSpaceValidationError.unsafeRelativePath(relPath)
        }
        if relPath.hasPrefix("/") || relPath.contains("\\") || relPath.unicodeScalars.contains("\0") {
            throw SharedSpaceValidationError.unsafeRelativePath(relPath)
        }
        // Reject Windows drive prefixes like "C:" or unc prefixes.
        let scalars = Array(relPath.unicodeScalars)
        if scalars.count >= 2 && scalars[1] == ":" {
            let first = scalars[0]
            if ("A"..."Z").contains(first) || ("a"..."z").contains(first) {
                throw SharedSpaceValidationError.unsafeRelativePath(relPath)
            }
        }
        let segments = relPath.split(separator: "/", omittingEmptySubsequences: false)
        for seg in segments {
            if seg.isEmpty || seg == "." || seg == ".." {
                throw SharedSpaceValidationError.unsafeRelativePath(relPath)
            }
            if seg.hasSuffix(" ") || seg.hasSuffix(".") {
                // Reject trailing dots/spaces incompatible with Windows filenames if needed? Keep strict for "."/"..".
            }
        }
    }

    static func validateBoardLifetime(_ seconds: Int64, limits: SharedSpaceLimits = .current) throws {
        guard seconds >= limits.minBoardLifetimeSeconds && seconds <= limits.maxBoardLifetimeSeconds else {
            throw SharedSpaceValidationError.invalidLifetime(seconds)
        }
    }
}
