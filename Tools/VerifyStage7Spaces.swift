import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct VerifyStage7Spaces {
    struct FixtureBundle: Codable {
        let limits: SharedSpaceLimits
        let organizerPublicKeyB64: String
        let memberPublicKeyB64: String
        let spaceFolder: SharedSpace
        let spaceBoard: SharedSpace
        let closedSpace: SharedSpace
        let members: [SpaceDeviceMember]
        let items: [SpaceItem]
        let localBinding: SpaceLocalFileBinding
        let operations: [SpaceOperation]
        let transferGrant: SpaceTransferGrant
        let snapshotPage: SpaceSnapshotPage
        let tombstone: SpaceClosedTombstone

        enum CodingKeys: String, CodingKey {
            case limits
            case organizerPublicKeyB64 = "organizer_public_key_b64"
            case memberPublicKeyB64 = "member_public_key_b64"
            case spaceFolder = "space_folder"
            case spaceBoard = "space_board"
            case closedSpace = "closed_space"
            case members
            case items
            case localBinding = "local_binding"
            case operations
            case transferGrant = "transfer_grant"
            case snapshotPage = "snapshot_page"
            case tombstone
        }
    }

    struct InviteCasesBundle: Codable {
        struct LinkCase: Codable {
            let name: String
            let url: String
            let allowLoopback: Bool
            let expectValid: Bool
            let expectedSpaceId: String?
            let expectedInviteId: String?
            let expectedError: String?

            enum CodingKeys: String, CodingKey {
                case name
                case url
                case allowLoopback = "allow_loopback"
                case expectValid = "expect_valid"
                case expectedSpaceId = "expected_space_id"
                case expectedInviteId = "expected_invite_id"
                case expectedError = "expected_error"
            }
        }

        struct ExpiryCase: Codable {
            let name: String
            let mode: SpaceMode
            let createdAtMs: Int64
            let expiresAtMs: Int64?
            let checkAtMs: Int64
            let expectState: SpaceState

            enum CodingKeys: String, CodingKey {
                case name
                case mode
                case createdAtMs = "created_at_ms"
                case expiresAtMs = "expires_at_ms"
                case checkAtMs = "check_at_ms"
                case expectState = "expect_state"
            }
        }

        let linkCases: [LinkCase]
        let expiryCases: [ExpiryCase]

        enum CodingKeys: String, CodingKey {
            case linkCases = "link_cases"
            case expiryCases = "expiry_cases"
        }
    }

    struct SyncScenariosBundle: Codable {
        struct SyntheticFile: Codable {
            let relPath: String
            let sizeBytes: Int

            enum CodingKeys: String, CodingKey {
                case relPath = "rel_path"
                case sizeBytes = "size_bytes"
            }
        }

        let initialNoteText: String
        let winnerNoteText: String
        let staleNoteText: String
        let initialPosition: SpaceBoardPosition
        let acceptedPosition: SpaceBoardPosition
        let stalePosition: SpaceBoardPosition
        let syntheticFiles: [SyntheticFile]

        enum CodingKeys: String, CodingKey {
            case initialNoteText = "initial_note_text"
            case winnerNoteText = "winner_note_text"
            case staleNoteText = "stale_note_text"
            case initialPosition = "initial_position"
            case acceptedPosition = "accepted_position"
            case stalePosition = "stale_position"
            case syntheticFiles = "synthetic_files"
        }
    }

    struct TransferCasesBundle: Codable {
        struct SyntheticSpec: Codable {
            let name: String
            let relPath: String
            let sizeBytes: Int
            let seedByte: UInt8
            let stride: UInt8

            enum CodingKeys: String, CodingKey {
                case name
                case relPath = "rel_path"
                case sizeBytes = "size_bytes"
                case seedByte = "seed_byte"
                case stride
            }
        }

        struct LargeOffsetCase: Codable {
            let virtualSizeBytes: UInt64
            let resumeOffset: UInt64
            let expectedRemainingBytes: UInt64
            let expectedTailWindowStart: UInt64
            let expectedTailWindowLength: UInt64

            enum CodingKeys: String, CodingKey {
                case virtualSizeBytes = "virtual_size_bytes"
                case resumeOffset = "resume_offset"
                case expectedRemainingBytes = "expected_remaining_bytes"
                case expectedTailWindowStart = "expected_tail_window_start"
                case expectedTailWindowLength = "expected_tail_window_length"
            }
        }

        let files: [SyntheticSpec]
        let interruptAfterBytes: UInt64
        let sameSizeReplacementSeedByte: UInt8
        let largeOffsetCase: LargeOffsetCase

        enum CodingKeys: String, CodingKey {
            case files
            case interruptAfterBytes = "interrupt_after_bytes"
            case sameSizeReplacementSeedByte = "same_size_replacement_seed_byte"
            case largeOffsetCase = "large_offset_case"
        }
    }

    struct UISortingCasesBundle: Codable {
        let members: [SpaceDeviceMember]
        let items: [SpaceItem]
        let expectedNameAscIds: [String]
        let expectedSizeDescIds: [String]
        let allAvailabilities: [SpaceFileAvailability]

        enum CodingKeys: String, CodingKey {
            case members
            case items
            case expectedNameAscIds = "expected_name_asc_ids"
            case expectedSizeDescIds = "expected_size_desc_ids"
            case allAvailabilities = "all_availabilities"
        }
    }

    static func mapLinkError(_ error: SharedSpaceLinkError) -> String {
        switch error {
        case .invalidURL: "invalid_url"
        case .unsupportedScheme: "unsupported_scheme"
        case .insecureOrigin: "insecure_origin"
        case .invalidSpaceIdentifier: "invalid_space_identifier"
        case .invalidInviteIdentifier: "invalid_invite_identifier"
        case .querySecretForbidden: "query_secret_forbidden"
        case .missingOrInvalidSecret: "missing_or_invalid_secret"
        }
    }

    private static func verifyCanvasZonesGeometry(check: (Bool, String) -> Void) throws {
        struct ParityFixture: Decodable {
            struct FixtureItem: Decodable {
                let itemId: String
                let kind: SpaceItemKind
                let authorDeviceId: String
                let parentFolderId: String?
                let zoneId: String?
                let title: String
                let noteText: String?
                let revision: UInt64
                let deleted: Bool
                let boardPosition: SpaceBoardPosition
                let file: SpaceFileMetadata?

                enum CodingKeys: String, CodingKey {
                    case itemId = "item_id"
                    case kind
                    case authorDeviceId = "author_device_id"
                    case parentFolderId = "parent_folder_id"
                    case zoneId = "zone_id"
                    case title
                    case noteText = "note_text"
                    case revision
                    case deleted
                    case boardPosition = "board_position"
                    case file
                }
            }

            struct ExpectedPlacement: Decodable {
                let zoneId: String?
                let localPosition: SpaceBoardPosition
                let worldPosition: SpaceBoardPosition
                let itemRevision: UInt64
                let zoneRevisions: [String: UInt64]

                enum CodingKeys: String, CodingKey {
                    case zoneId = "zone_id"
                    case localPosition = "local_position"
                    case worldPosition = "world_position"
                    case itemRevision = "item_revision"
                    case zoneRevisions = "zone_revisions"
                }
            }

            struct ExpectedItemState: Decodable {
                let itemId: String
                let zoneId: String?
                let localPosition: SpaceBoardPosition
                let worldPosition: SpaceBoardPosition
                let itemRevision: UInt64
                let deleted: Bool

                enum CodingKeys: String, CodingKey {
                    case itemId = "item_id"
                    case zoneId = "zone_id"
                    case localPosition = "local_position"
                    case worldPosition = "world_position"
                    case itemRevision = "item_revision"
                    case deleted
                }
            }

            struct FixtureCase: Decodable {
                let name: String
                let op: String
                let itemId: String?
                let zoneId: String?
                let sourceZoneId: String?
                let targetZoneId: String?
                let worldOrigin: SpaceCanvasPoint?
                let targetWorldOrigin: SpaceCanvasPoint?
                let expected: ExpectedPlacement?
                let expectedZonePosition: SpaceBoardPosition?
                let expectedZoneRevisions: [String: UInt64]?
                let expectedDetachedActiveIds: [String]?
                let expectedRemainingZones: [String]?
                let expectedItems: [ExpectedItemState]?

                enum CodingKeys: String, CodingKey {
                    case name, op
                    case itemId = "item_id"
                    case zoneId = "zone_id"
                    case sourceZoneId = "source_zone_id"
                    case targetZoneId = "target_zone_id"
                    case worldOrigin = "world_origin"
                    case targetWorldOrigin = "target_world_origin"
                    case expected
                    case expectedZonePosition = "expected_zone_position"
                    case expectedZoneRevisions = "expected_zone_revisions"
                    case expectedDetachedActiveIds = "expected_detached_active_ids"
                    case expectedRemainingZones = "expected_remaining_zones"
                    case expectedItems = "expected_items"
                }
            }

            let schemaVersion: Int
            let spaceId: String
            let organizerDeviceId: String
            let initialZones: [SpaceCanvasZone]
            let initialItems: [FixtureItem]
            let cases: [FixtureCase]

            enum CodingKeys: String, CodingKey {
                case schemaVersion = "schema_version"
                case spaceId = "space_id"
                case organizerDeviceId = "organizer_device_id"
                case initialZones = "initial_zones"
                case initialItems = "initial_items"
                case cases
            }
        }

        func makeDoc(spaceId: String, orgId: String) -> SharedSpaceDocument {
            SharedSpaceDocument(
                space: SharedSpace(
                    spaceId: spaceId,
                    title: "Canvas Zones Test",
                    organizerDeviceId: orgId,
                    mode: .board,
                    preferredView: .board,
                    state: .active,
                    createdAtMs: 1_000,
                    expiresAtMs: 100_000,
                    catalogRevision: 1,
                    accessGeneration: 1,
                    lastSyncedAtMs: 1_000
                ),
                members: [
                    SpaceDeviceMember(
                        deviceId: orgId,
                        publicKeyB64: "pub-org",
                        displayName: "Organizer",
                        deviceLabel: nil,
                        role: .organizer,
                        status: .approved,
                        isTemporaryGuest: false,
                        joinedAtMs: 1_000,
                        lastSeenAtMs: 1_000,
                        accessGeneration: 1
                    ),
                ],
                items: [],
                opLog: [],
                invites: []
            )
        }

        func makeItem(spaceId: String, itemId: String, authorId: String, x: Double, y: Double, z: Int) -> SpaceItem {
            SpaceItem(
                itemId: itemId,
                spaceId: spaceId,
                kind: .note,
                authorDeviceId: authorId,
                parentFolderId: "folder-one",
                title: "Item \(itemId)",
                noteText: "Body \(itemId)",
                linkURL: nil,
                file: nil,
                boardPosition: SpaceBoardPosition(x: x, y: y, width: 220, height: 140, zIndex: z),
                zoneId: nil,
                revision: 1,
                createdAtMs: 1_000,
                updatedAtMs: 1_000,
                deleted: false
            )
        }

        func approx(_ a: Double, _ b: Double, _ eps: Double = 1e-12) -> Bool {
            abs(a - b) <= eps
        }

        // 1. Direct shared Rust parity fixture (not copied or modified)
        let parityURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("windows/crates/downdone-core/tests/fixtures/canvas-zones-geometry.json")
        let fixture = try JSONDecoder().decode(ParityFixture.self, from: Data(contentsOf: parityURL))
        check(fixture.schemaVersion == 1, "canvas-zones-geometry fixture schema_version == 1")

        var doc = makeDoc(spaceId: fixture.spaceId, orgId: fixture.organizerDeviceId)
        doc.canvas = SpaceCanvasLayout(schemaVersion: 1, zones: fixture.initialZones)
        for fi in fixture.initialItems {
            doc.items.append(
                SpaceItem(
                    itemId: fi.itemId,
                    spaceId: fixture.spaceId,
                    kind: fi.kind,
                    authorDeviceId: fi.authorDeviceId,
                    parentFolderId: fi.parentFolderId,
                    title: fi.title,
                    noteText: fi.noteText,
                    linkURL: nil,
                    file: fi.file,
                    boardPosition: fi.boardPosition,
                    zoneId: fi.zoneId,
                    revision: fi.revision,
                    createdAtMs: 1_000,
                    updatedAtMs: 1_000,
                    deleted: fi.deleted
                )
            )
        }
        try doc.validateCanvas()
        let originalNote = doc.items[0]
        let originalFile = doc.items[1]

        for c in fixture.cases {
            var caseOk = true
            switch c.op {
            case "put_item_in_zone":
                let p = try doc.putItemInZone(
                    itemId: c.itemId!,
                    targetZoneId: c.targetZoneId!,
                    targetWorldOrigin: c.targetWorldOrigin,
                    updatedAtMs: 2_000
                )
                let exp = c.expected!
                caseOk = p.zoneId == exp.zoneId
                    && p.localPosition == exp.localPosition
                    && p.worldPosition == exp.worldPosition
                    && p.itemRevision == exp.itemRevision
                    && exp.zoneRevisions.allSatisfy { doc.canvasZone($0.key)?.revision == $0.value }
            case "move_zone":
                let moved = try doc.moveZone(zoneId: c.zoneId!, worldOrigin: c.worldOrigin!)
                caseOk = moved.boardPosition == c.expectedZonePosition!
                    && c.expectedZoneRevisions!.allSatisfy { doc.canvasZone($0.key)?.revision == $0.value }
            case "transfer_item_zone":
                let p = try doc.transferItemZone(
                    itemId: c.itemId!,
                    sourceZoneId: c.sourceZoneId!,
                    targetZoneId: c.targetZoneId!,
                    targetWorldOrigin: c.targetWorldOrigin,
                    updatedAtMs: 2_500
                )
                let exp = c.expected!
                caseOk = p.zoneId == exp.zoneId
                    && p.localPosition == exp.localPosition
                    && p.worldPosition == exp.worldPosition
                    && p.itemRevision == exp.itemRevision
                    && exp.zoneRevisions.allSatisfy { doc.canvasZone($0.key)?.revision == $0.value }
            case "move_canvas_item":
                let p = try doc.moveCanvasItem(
                    itemId: c.itemId!,
                    targetWorldOrigin: c.targetWorldOrigin!,
                    updatedAtMs: 2_600
                )
                let exp = c.expected!
                caseOk = p.zoneId == exp.zoneId
                    && p.localPosition == exp.localPosition
                    && p.worldPosition == exp.worldPosition
                    && p.itemRevision == exp.itemRevision
                    && exp.zoneRevisions.allSatisfy { doc.canvasZone($0.key)?.revision == $0.value }
            case "extract_item_from_zone":
                let p = try doc.extractItemFromZone(
                    itemId: c.itemId!,
                    sourceZoneId: c.sourceZoneId!,
                    targetWorldOrigin: c.targetWorldOrigin,
                    updatedAtMs: 2_700
                )
                let exp = c.expected!
                caseOk = p.zoneId == exp.zoneId
                    && p.localPosition == exp.localPosition
                    && p.worldPosition == exp.worldPosition
                    && p.itemRevision == exp.itemRevision
                    && exp.zoneRevisions.allSatisfy { doc.canvasZone($0.key)?.revision == $0.value }
            case "dissolve_zone":
                let detached = try doc.dissolveZone(zoneId: c.zoneId!, updatedAtMs: 3_000)
                let remaining = doc.canvas?.zones.map(\.zoneId) ?? []
                caseOk = detached == c.expectedDetachedActiveIds!
                    && remaining == c.expectedRemainingZones!
            default:
                caseOk = false
            }

            if let expectedItems = c.expectedItems {
                for exp in expectedItems {
                    guard let item = doc.items.first(where: { $0.itemId == exp.itemId }) else {
                        caseOk = false
                        break
                    }
                    caseOk = caseOk
                        && item.zoneId == exp.zoneId
                        && item.boardPosition == exp.localPosition
                        && doc.worldPosition(for: item) == exp.worldPosition
                        && item.revision == exp.itemRevision
                        && item.deleted == exp.deleted
                }
            }
            try doc.validateCanvas()
            check(caseOk, "geometry parity case '\(c.name)'")
        }

        let finalNote = doc.items.first { $0.itemId == "card-note" }!
        let finalFile = doc.items.first { $0.itemId == "card-file" }!
        check(
            finalNote.authorDeviceId == originalNote.authorDeviceId
                && finalNote.parentFolderId == originalNote.parentFolderId
                && finalNote.noteText == originalNote.noteText
                && finalNote.title == originalNote.title
                && finalFile.authorDeviceId == originalFile.authorDeviceId
                && finalFile.parentFolderId == originalFile.parentFolderId
                && finalFile.file == originalFile.file
                && doc.items.allSatisfy { $0.zoneId == nil }
                && (doc.items.first { $0.itemId == "card-deleted" }?.deleted == true),
            "geometry parity preserves metadata, ownership, folder hierarchy, file bindings, and deleted tombstone"
        )

        // 2. Non-dyadic fractional and negative coordinates + folder independence
        var fracDoc = makeDoc(spaceId: "sp-frac", orgId: "dev-org")
        fracDoc.items.append(makeItem(spaceId: "sp-frac", itemId: "c1", authorId: "dev-org", x: -33.33, y: 17.77, z: 3))
        fracDoc.items.append(makeItem(spaceId: "sp-frac", itemId: "c2", authorId: "dev-org", x: 0.1, y: -0.2, z: 7))
        let membersMap = Dictionary(fracDoc.members.map { ($0.deviceId, $0) }, uniquingKeysWith: { first, _ in first })
        let folderBefore = MainActor.assumeIsolated {
            SharedSpacesManager.sortAndFilterItems(fracDoc.items, membersById: membersMap, parentFolderId: "folder-one")
        }

        try fracDoc.createZone(
            zoneId: "z1",
            title: "Alpha",
            authorDeviceId: "dev-org",
            boardPosition: SpaceBoardPosition(x: -101.1, y: 44.3, width: 300, height: 200, zIndex: 1)
        )
        try fracDoc.createZone(
            zoneId: "z2",
            title: "Beta",
            authorDeviceId: "dev-org",
            boardPosition: SpaceBoardPosition(x: 205.7, y: -89.4, width: 300, height: 200, zIndex: 2)
        )
        let entered = try fracDoc.putItemInZone(itemId: "c1", targetZoneId: "z1", updatedAtMs: 2)
        check(approx(entered.worldPosition.x, -33.33) && approx(entered.worldPosition.y, 17.77),
              "fractional enter preserves world coordinates")
        let renamed = try fracDoc.renameZone(zoneId: "z1", newTitle: "  Alpha Renamed  ")
        check(renamed.title == "Alpha Renamed" && renamed.revision == 3 && fracDoc.items[0].revision == 2,
              "renameZone trims title and bumps only zone revision")
        let transferred = try fracDoc.transferItemZone(itemId: "c1", sourceZoneId: "z1", targetZoneId: "z2", updatedAtMs: 3)
        check(approx(transferred.worldPosition.x, -33.33) && approx(transferred.worldPosition.y, 17.77),
              "fractional transfer preserves world coordinates")
        let explicit = try fracDoc.transferItemZone(
            itemId: "c1",
            sourceZoneId: "z2",
            targetZoneId: "z1",
            targetWorldOrigin: SpaceCanvasPoint(x: 12.34, y: -56.78),
            updatedAtMs: 4
        )
        check(
            explicit.localPosition.x == 12.34 - (-101.1)
                && explicit.localPosition.y == -56.78 - 44.3
                && approx(explicit.worldPosition.x, 12.34)
                && approx(explicit.worldPosition.y, -56.78),
            "fractional explicit transfer converts world point once"
        )
        let extracted = try fracDoc.extractItemFromZone(itemId: "c1", sourceZoneId: "z1", updatedAtMs: 5)
        check(approx(extracted.worldPosition.x, 12.34) && approx(extracted.worldPosition.y, -56.78),
              "fractional extract preserves world coordinates")
        let folderAfter = MainActor.assumeIsolated {
            SharedSpacesManager.sortAndFilterItems(fracDoc.items, membersById: membersMap, parentFolderId: "folder-one")
        }
        check(
            folderAfter.map(\.itemId) == folderBefore.map(\.itemId) && fracDoc.items[0].parentFolderId == "folder-one",
            "folder hierarchy and sorting stay independent of zones"
        )

        // 3. Legacy document migration and disk reopen round-trip
        let legacyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VerifyStage7ZonesLegacy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: legacyDir) }
        let store1 = try SharedSpaceStore(directoryURL: legacyDir)
        var legacyDoc = makeDoc(spaceId: "sp-legacy-zones", orgId: "dev-org")
        var unpos = makeItem(spaceId: "sp-legacy-zones", itemId: "legacy-1", authorId: "dev-org", x: 0, y: 0, z: 1)
        unpos.boardPosition = nil
        legacyDoc.items = [unpos]
        try legacyDoc.createZone(
            zoneId: "zone-legacy",
            title: "Inbox",
            authorDeviceId: "dev-org",
            boardPosition: SpaceBoardPosition(x: -50, y: 25, width: 400, height: 300, zIndex: 1)
        )
        check(legacyDoc.items[0].boardPosition == nil, "createZone keeps legacy unpositioned item untouched")
        let legacyBeforeErr = legacyDoc
        do {
            _ = try legacyDoc.putItemInZone(itemId: "legacy-1", targetZoneId: "zone-legacy", updatedAtMs: 20)
            check(false, "putItemInZone rejects unpositioned item")
        } catch SpaceCanvasError.invalidGeometry {
            check(legacyDoc == legacyBeforeErr, "putItemInZone failure leaves legacy doc unchanged")
        }
        try store1.saveSpaceDocument(legacyDoc)
        let store2 = try SharedSpaceStore(directoryURL: legacyDir)
        let loadedLegacy = try store2.loadSpaceDocument(spaceId: "sp-legacy-zones")!
        check(loadedLegacy == legacyDoc, "legacy zone doc reloads identically from disk")
        var migrated = try loadedLegacy.migratedToCanvas()
        check(try migrated.migratedToCanvas() == migrated && migrated.items[0].boardPosition != nil,
              "explicit migration assigns position idempotently")
        try migrated.putItemInZone(
            itemId: "legacy-1",
            targetZoneId: "zone-legacy",
            targetWorldOrigin: SpaceCanvasPoint(x: 10.5, y: 75.25),
            updatedAtMs: 30
        )
        try store2.saveSpaceDocument(migrated)
        let store3 = try SharedSpaceStore(directoryURL: legacyDir)
        let reopenedMigrated = try store3.loadSpaceDocument(spaceId: "sp-legacy-zones")!
        let reopenedWorld = reopenedMigrated.worldPosition(for: reopenedMigrated.items[0])
        check(reopenedMigrated == migrated && reopenedWorld?.x == 10.5 && reopenedWorld?.y == 75.25,
              "migrated zoned item persists across disk reopen")

        // 4. Invalid inputs, overflow, limits, and store rejection
        var guardDoc = makeDoc(spaceId: "sp-guard", orgId: "dev-org")
        try guardDoc.createZone(
            zoneId: "z1",
            title: "One",
            authorDeviceId: "dev-org",
            boardPosition: SpaceBoardPosition(x: 10, y: 20, width: 300, height: 200, zIndex: 1)
        )
        try guardDoc.createZone(
            zoneId: "z2",
            title: "Two",
            authorDeviceId: "dev-org",
            boardPosition: SpaceBoardPosition(x: 400, y: 20, width: 300, height: 200, zIndex: 2)
        )
        guardDoc.items.append(makeItem(spaceId: "sp-guard", itemId: "free", authorId: "dev-org", x: 15, y: 25, z: 3))
        var inZ1 = makeItem(spaceId: "sp-guard", itemId: "in-z1", authorId: "dev-org", x: 5, y: 5, z: 4)
        inZ1.zoneId = "z1"
        guardDoc.items.append(inZ1)
        var delFree = makeItem(spaceId: "sp-guard", itemId: "del", authorId: "dev-org", x: 5, y: 5, z: 5)
        delFree.deleted = true
        guardDoc.items.append(delFree)
        var delInZ1 = makeItem(spaceId: "sp-guard", itemId: "del-z1", authorId: "dev-org", x: Double.greatestFiniteMagnitude / 2.0, y: 0, z: 6)
        delInZ1.zoneId = "z1"
        delInZ1.deleted = true
        guardDoc.items.append(delInZ1)
        let guardSnapshot = guardDoc

        func expectError<E: Error & Equatable>(_ expected: E, _ label: String, _ block: () throws -> Void) {
            do {
                try block()
                check(false, label)
            } catch let actual as E {
                check(actual == expected, label)
            } catch {
                check(false, "\(label) (unexpected error: \(error))")
            }
        }
        func expectThrows(_ label: String, _ block: () throws -> Void) {
            do {
                try block()
                check(false, label)
            } catch {
                check(true, label)
            }
        }

        let unitFrame = SpaceBoardPosition(x: 0, y: 0, width: 10, height: 10, zIndex: 1)
        expectError(SpaceCanvasError.duplicateZoneId("z1"), "duplicate zone id rejected") {
            try guardDoc.createZone(zoneId: "z1", title: "Dup", authorDeviceId: "dev-org", boardPosition: unitFrame)
        }
        expectThrows("invalid pipe zone id rejected") {
            try guardDoc.createZone(zoneId: "bad|id", title: "Title", authorDeviceId: "dev-org", boardPosition: unitFrame)
        }
        expectThrows("whitespace zone id rejected") {
            try guardDoc.createZone(zoneId: " ", title: "Title", authorDeviceId: "dev-org", boardPosition: unitFrame)
        }
        expectThrows("oversized zone title rejected") {
            try guardDoc.renameZone(zoneId: "z1", newTitle: String(repeating: "a", count: SharedSpaceLimits.current.maxTitleBytes + 1))
        }
        expectThrows("blank zone title rejected") {
            try guardDoc.renameZone(zoneId: "z1", newTitle: "   ")
        }
        expectError(SpaceCanvasError.zoneNotFound("missing"), "rename missing zone rejected") {
            try guardDoc.renameZone(zoneId: "missing", newTitle: "Ok")
        }
        for (idx, badFrame) in [
            SpaceBoardPosition(x: .nan, y: 0, width: 10, height: 10, zIndex: 1),
            SpaceBoardPosition(x: 0, y: .infinity, width: 10, height: 10, zIndex: 1),
            SpaceBoardPosition(x: 0, y: -.infinity, width: 10, height: 10, zIndex: 1),
            SpaceBoardPosition(x: 0, y: 0, width: 0, height: 10, zIndex: 1),
            SpaceBoardPosition(x: 0, y: 0, width: 10, height: -5, zIndex: 1),
        ].enumerated() {
            expectThrows("bad zone frame #\(idx) rejected") {
                try guardDoc.createZone(zoneId: "z-bad-\(idx)", title: "Bad", authorDeviceId: "dev-org", boardPosition: badFrame)
            }
        }
        expectThrows("moveZone finite addition overflow (via deleted child) rejected") {
            try guardDoc.moveZone(zoneId: "z1", worldOrigin: SpaceCanvasPoint(x: Double.greatestFiniteMagnitude, y: 0))
        }
        expectThrows("putItemInZone negative infinity rejected") {
            try guardDoc.putItemInZone(itemId: "free", targetZoneId: "z1", targetWorldOrigin: SpaceCanvasPoint(x: -.infinity, y: 0), updatedAtMs: 2)
        }
        expectThrows("moveCanvasItem NaN rejected") {
            try guardDoc.moveCanvasItem(itemId: "free", targetWorldOrigin: SpaceCanvasPoint(x: .nan, y: 1), updatedAtMs: 2)
        }
        expectThrows("extractItemFromZone infinity rejected") {
            try guardDoc.extractItemFromZone(itemId: "in-z1", sourceZoneId: "z1", targetWorldOrigin: SpaceCanvasPoint(x: .infinity, y: 0), updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.itemAlreadyInZone("z1"), "putItemInZone already in zone rejected") {
            try guardDoc.putItemInZone(itemId: "in-z1", targetZoneId: "z2", updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.sameZoneTransfer("z1"), "same-zone transfer rejected") {
            try guardDoc.transferItemZone(itemId: "in-z1", sourceZoneId: "z1", targetZoneId: "z1", updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.zoneMembershipMismatch(expected: "z2", actual: "z1"), "transfer membership mismatch rejected") {
            try guardDoc.transferItemZone(itemId: "in-z1", sourceZoneId: "z2", targetZoneId: "z1", updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.itemNotInZone("free"), "extract item not in zone rejected") {
            try guardDoc.extractItemFromZone(itemId: "free", sourceZoneId: "z1", updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.zoneMembershipMismatch(expected: "z2", actual: "z1"), "extract membership mismatch rejected") {
            try guardDoc.extractItemFromZone(itemId: "in-z1", sourceZoneId: "z2", updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.itemDeleted("del"), "put deleted item rejected") {
            try guardDoc.putItemInZone(itemId: "del", targetZoneId: "z1", updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.itemDeleted("del-z1"), "transfer deleted item rejected") {
            try guardDoc.transferItemZone(itemId: "del-z1", sourceZoneId: "z1", targetZoneId: "z2", updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.itemDeleted("del-z1"), "extract deleted item rejected") {
            try guardDoc.extractItemFromZone(itemId: "del-z1", sourceZoneId: "z1", updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.itemDeleted("del-z1"), "move deleted item rejected") {
            try guardDoc.moveCanvasItem(itemId: "del-z1", targetWorldOrigin: SpaceCanvasPoint(x: 0, y: 0), updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.itemNotFound("missing"), "put missing item rejected") {
            try guardDoc.putItemInZone(itemId: "missing", targetZoneId: "z1", updatedAtMs: 2)
        }
        expectError(SpaceCanvasError.zoneNotFound("missing"), "dissolve missing zone rejected") {
            try guardDoc.dissolveZone(zoneId: "missing", updatedAtMs: 2)
        }
        check(guardDoc == guardSnapshot, "failed geometry operations leave document unchanged")

        // Finite subtraction overflow
        var extremeDoc = makeDoc(spaceId: "sp-extreme", orgId: "dev-org")
        try extremeDoc.createZone(
            zoneId: "z-ext",
            title: "Extreme",
            authorDeviceId: "dev-org",
            boardPosition: SpaceBoardPosition(x: -Double.greatestFiniteMagnitude, y: 0, width: 100, height: 100, zIndex: 1)
        )
        extremeDoc.items.append(makeItem(spaceId: "sp-extreme", itemId: "it-ext", authorId: "dev-org", x: Double.greatestFiniteMagnitude, y: 0, z: 2))
        let extremeSnapshot = extremeDoc
        expectThrows("finite subtraction overflow rejected") {
            try extremeDoc.putItemInZone(itemId: "it-ext", targetZoneId: "z-ext", updatedAtMs: 2)
        }
        check(extremeDoc == extremeSnapshot, "subtraction overflow leaves document unchanged")

        // Future canvas schema rejected
        var futureDoc = guardDoc
        futureDoc.canvas = SpaceCanvasLayout(schemaVersion: 2, zones: futureDoc.canvas!.zones)
        let futureSnapshot = futureDoc
        expectError(SpaceCanvasError.unsupportedCanvasVersion(2), "future canvas schema rejected") {
            try futureDoc.renameZone(zoneId: "z1", newTitle: "Nope")
        }
        check(futureDoc == futureSnapshot, "future canvas schema error leaves doc unchanged")

        // Revision overflow on zone and item (must NOT trap in Swift)
        var maxRevDoc = makeDoc(spaceId: "sp-rev", orgId: "dev-org")
        try maxRevDoc.createZone(
            zoneId: "z-max",
            title: "Max",
            authorDeviceId: "dev-org",
            boardPosition: SpaceBoardPosition(x: 0, y: 0, width: 100, height: 100, zIndex: 1)
        )
        maxRevDoc.canvas?.zones[0].revision = .max
        maxRevDoc.items.append(makeItem(spaceId: "sp-rev", itemId: "it-max", authorId: "dev-org", x: 10, y: 10, z: 2))
        let maxRevSnapshot = maxRevDoc
        expectError(SpaceCanvasError.revisionOverflow, "renameZone revision overflow returns error") {
            try maxRevDoc.renameZone(zoneId: "z-max", newTitle: "Next")
        }
        expectError(SpaceCanvasError.revisionOverflow, "moveZone revision overflow returns error") {
            try maxRevDoc.moveZone(zoneId: "z-max", worldOrigin: SpaceCanvasPoint(x: 1, y: 1))
        }
        expectError(SpaceCanvasError.revisionOverflow, "putItemInZone zone revision overflow returns error") {
            try maxRevDoc.putItemInZone(itemId: "it-max", targetZoneId: "z-max", updatedAtMs: 2)
        }
        check(maxRevDoc == maxRevSnapshot, "revision overflow leaves doc unchanged")

        // Zone limit enforcement
        var limitedDoc = makeDoc(spaceId: "sp-limit", orgId: "dev-org")
        limitedDoc.canvas = SpaceCanvasLayout(
            schemaVersion: 1,
            zones: (0..<SharedSpaceLimits.current.maxItemsPerSpace).map { i in
                SpaceCanvasZone(
                    zoneId: "z-\(i)",
                    title: "Z",
                    authorDeviceId: "dev-org",
                    revision: 1,
                    boardPosition: unitFrame
                )
            }
        )
        expectError(SpaceCanvasError.zoneLimitExceeded, "zone limit enforced") {
            try limitedDoc.createZone(zoneId: "z-overflow", title: "Too many", authorDeviceId: "dev-org", boardPosition: unitFrame)
        }
        check(limitedDoc.canvas?.zones.count == SharedSpaceLimits.current.maxItemsPerSpace, "zone count stays at limit")

        // Store rejects invalid pipe zone identifier
        var badStoreDoc = makeDoc(spaceId: "sp-store", orgId: "dev-org")
        badStoreDoc.canvas = SpaceCanvasLayout(
            schemaVersion: 1,
            zones: [SpaceCanvasZone(zoneId: "bad|zone", title: "Ok", authorDeviceId: "dev-org", revision: 1, boardPosition: unitFrame)]
        )
        expectThrows("store rejects bad|zone identifier") {
            try store3.saveSpaceDocument(badStoreDoc)
        }
    }

    private static func verifyCanvasZonesSync(check: (Bool, String) -> Void) throws {
        // 1. Exact rawValue parity for all 8 zone actions
        let expectedRawValues: [(SpaceOperationAction, String)] = [
            (.createZone, "create_zone"),
            (.renameZone, "rename_zone"),
            (.moveZone, "move_zone"),
            (.dissolveZone, "dissolve_zone"),
            (.putItemInZone, "put_item_in_zone"),
            (.transferItemZone, "transfer_item_zone"),
            (.extractItemFromZone, "extract_item_from_zone"),
            (.moveCanvasItem, "move_canvas_item"),
        ]
        check(
            expectedRawValues.allSatisfy { $0.0.rawValue == $0.1 },
            "all 8 SpaceOperationAction zone rawValues match Rust exactly"
        )

        final class SyncHarness {
            let dir: URL
            let store: SharedSpaceStore
            let access: SharedSpaceAccessController
            let sync: SharedSpaceSyncEngine
            let spaceId: String
            let organizer: SharedSpaceDeviceIdentity
            let memberA: SharedSpaceDeviceIdentity
            let memberB: SharedSpaceDeviceIdentity
            let viewer: SharedSpaceDeviceIdentity
            let pending: SharedSpaceDeviceIdentity

            init(mode: SpaceMode = .folder) throws {
                self.dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("VerifyStage7ZonesSync-\(UUID().uuidString)", isDirectory: true)
                self.store = try SharedSpaceStore(directoryURL: dir)
                self.access = SharedSpaceAccessController(store: store)
                self.sync = SharedSpaceSyncEngine(store: store, access: access)
                self.organizer = SharedSpaceDeviceIdentity()
                self.memberA = SharedSpaceDeviceIdentity()
                self.memberB = SharedSpaceDeviceIdentity()
                self.viewer = SharedSpaceDeviceIdentity()
                self.pending = SharedSpaceDeviceIdentity()

                let created = try access.createSpace(
                    title: "Zones Sync Room",
                    mode: mode,
                    organizerIdentity: organizer,
                    organizerDisplayName: "Organizer",
                    lifetimeSeconds: mode == .board ? 3_600 : nil,
                    nowMs: 1_000
                )
                self.spaceId = created.document.space.spaceId
                let link = created.inviteLink
                let participants: [(SharedSpaceDeviceIdentity, String, SpaceRole?)] = [
                    (memberA, "Member A", .member),
                    (memberB, "Member B", .member),
                    (viewer, "Viewer", .viewer),
                    (pending, "Pending", nil),
                ]
                for (id, name, roleOpt) in participants {
                    try access.submitJoinRequest(
                        spaceId: spaceId,
                        inviteId: link.inviteId,
                        providedSecretHashHex: link.inviteSecretHashHex,
                        deviceId: id.deviceId,
                        publicKeyB64: id.publicKeyB64,
                        displayName: name,
                        isTemporaryGuest: false,
                        nowMs: 1_010
                    )
                    if let role = roleOpt {
                        try access.admitPendingMember(
                            spaceId: spaceId,
                            actorDeviceId: organizer.deviceId,
                            targetDeviceId: id.deviceId,
                            assignedRole: role,
                            nowMs: 1_020
                        )
                    }
                }
            }

            func cleanup() {
                try? FileManager.default.removeItem(at: dir)
            }

            func doc() throws -> SharedSpaceDocument {
                try store.loadSpaceDocument(spaceId: spaceId)!
            }

            func accessGen() throws -> UInt64 {
                try doc().space.accessGeneration
            }

            func zoneRev(_ zoneId: String) throws -> UInt64 {
                try doc().canvasZone(zoneId)!.revision
            }

            func itemRev(_ itemId: String) throws -> UInt64 {
                try doc().items.first { $0.itemId == itemId }!.revision
            }

            func addNote(itemId: String, authorId: String, x: Double, y: Double, z: Int) throws {
                var d = try doc()
                d.items.append(
                    SpaceItem(
                        itemId: itemId,
                        spaceId: spaceId,
                        kind: .note,
                        authorDeviceId: authorId,
                        parentFolderId: "folder-root",
                        title: "Note \(itemId)",
                        noteText: "Content \(itemId)",
                        linkURL: nil,
                        file: nil,
                        boardPosition: SpaceBoardPosition(x: x, y: y, width: 240, height: 160, zIndex: z),
                        zoneId: nil,
                        revision: 1,
                        createdAtMs: 1_050,
                        updatedAtMs: 1_050,
                        deleted: false
                    )
                )
                try store.saveSpaceDocument(d)
            }

            @discardableResult
            func applyCmd(
                actor: SharedSpaceDeviceIdentity,
                opId: String,
                kind: SpaceZoneCommandKind,
                nowMs: Int64
            ) throws -> SharedSpaceOpOutcome {
                let cmd = SpaceZoneCommand(
                    opId: opId,
                    spaceId: spaceId,
                    accessGeneration: try accessGen(),
                    createdAtMs: nowMs,
                    kind: kind
                )
                return try sync.applyZoneCommand(spaceId: spaceId, actor: actor, command: cmd, nowMs: nowMs)
            }

            func signRaw(
                actor: SharedSpaceDeviceIdentity,
                opId: String,
                action: SpaceOperationAction,
                targetItemId: String?,
                baseItemRevision: UInt64,
                payloadJson: String,
                nowMs: Int64
            ) throws -> SpaceOperation {
                try actor.signOperation(
                    SpaceOperation(
                        opId: opId,
                        spaceId: spaceId,
                        sequence: nil,
                        authorDeviceId: actor.deviceId,
                        baseItemRevision: baseItemRevision,
                        action: action,
                        targetItemId: targetItemId,
                        accessGeneration: try accessGen(),
                        createdAtMs: nowMs,
                        payloadJson: payloadJson,
                        signatureB64: ""
                    )
                )
            }
        }

        func zoneFrame(_ x: Double, _ y: Double) -> SpaceBoardPosition {
            SpaceBoardPosition(x: x, y: y, width: 400, height: 300, zIndex: 1)
        }

        func isApplied(_ outcome: SharedSpaceOpOutcome) -> Bool {
            if case .applied = outcome { return true }
            return false
        }

        // 2. Rust-format JSON decoding and exact revision checks for all 8 commands
        do {
            let h = try SyncHarness()
            defer { h.cleanup() }
            try h.addNote(itemId: "json-card", authorId: h.organizer.deviceId, x: 10, y: 20, z: 2)

            let rustSteps: [(String, SharedSpaceDeviceIdentity, SpaceOperationAction, String?, UInt64, String, () throws -> Bool)] = [
                (
                    "create_zone", h.memberA, .createZone, nil, 0,
                    #"{"zone_id":"rz-a","title":"Rust A","board_position":{"x":-10.5,"y":20.25,"width":300,"height":200,"z_index":1}}"#,
                    { let r = try h.zoneRev("rz-a"); let a = try h.doc().canvasZone("rz-a")?.authorDeviceId; return r == 1 && a == h.memberA.deviceId }
                ),
                (
                    "create_zone_b", h.organizer, .createZone, nil, 0,
                    #"{"zone_id":"rz-b","title":"Rust B","board_position":{"x":400,"y":-50,"width":300,"height":200,"z_index":2}}"#,
                    { try h.zoneRev("rz-b") == 1 }
                ),
                (
                    "rename_zone", h.memberA, .renameZone, nil, 1,
                    #"{"zone_id":"rz-a","base_zone_revision":1,"title":"Rust A2"}"#,
                    { let r = try h.zoneRev("rz-a"); let t = try h.doc().canvasZone("rz-a")?.title; return r == 2 && t == "Rust A2" }
                ),
                (
                    "move_zone", h.memberB, .moveZone, nil, 2,
                    #"{"zone_id":"rz-a","base_zone_revision":2,"world_origin":{"x":15.5,"y":-25.25}}"#,
                    { let r = try h.zoneRev("rz-a"); let x = try h.doc().canvasZone("rz-a")?.boardPosition.x; return r == 3 && x == 15.5 }
                ),
                (
                    "put_item_in_zone", h.memberA, .putItemInZone, "json-card", 1,
                    #"{"target_zone_id":"rz-a","base_target_zone_revision":3}"#,
                    { let ir = try h.itemRev("json-card"); let zr = try h.zoneRev("rz-a"); let zid = try h.doc().items[0].zoneId; return ir == 2 && zr == 4 && zid == "rz-a" }
                ),
                (
                    "move_canvas_item", h.memberB, .moveCanvasItem, "json-card", 2,
                    #"{"expected_zone_id":"rz-a","base_zone_revision":4,"target_world_origin":{"x":25.5,"y":-15.25}}"#,
                    { let ir = try h.itemRev("json-card"); let zr = try h.zoneRev("rz-a"); let d = try h.doc(); return ir == 3 && zr == 5 && d.worldPosition(for: d.items[0])?.x == 25.5 }
                ),
                (
                    "transfer_item_zone", h.memberA, .transferItemZone, "json-card", 3,
                    #"{"source_zone_id":"rz-a","base_source_zone_revision":5,"target_zone_id":"rz-b","base_target_zone_revision":1,"target_world_origin":null}"#,
                    { let ir = try h.itemRev("json-card"); let za = try h.zoneRev("rz-a"); let zb = try h.zoneRev("rz-b"); let zid = try h.doc().items[0].zoneId; return ir == 4 && za == 6 && zb == 2 && zid == "rz-b" }
                ),
                (
                    "extract_item_from_zone", h.memberB, .extractItemFromZone, "json-card", 4,
                    #"{"source_zone_id":"rz-b","base_source_zone_revision":2}"#,
                    { let ir = try h.itemRev("json-card"); let zb = try h.zoneRev("rz-b"); let zid = try h.doc().items[0].zoneId; return ir == 5 && zb == 3 && zid == nil }
                ),
                (
                    "dissolve_zone", h.organizer, .dissolveZone, nil, 6,
                    #"{"zone_id":"rz-a","base_zone_revision":6}"#,
                    { try h.doc().canvasZone("rz-a") == nil }
                ),
            ]
            for (idx, step) in rustSteps.enumerated() {
                let (label, actor, action, targetId, baseRev, json, verify) = step
                let revBefore = try h.doc().space.catalogRevision
                let logBefore = try h.doc().opLog.count
                let op = try h.signRaw(
                    actor: actor,
                    opId: "op-rust-\(idx)",
                    action: action,
                    targetItemId: targetId,
                    baseItemRevision: baseRev,
                    payloadJson: json,
                    nowMs: 2_000 + Int64(idx)
                )
                let outcome = try h.sync.applyAuthenticatedZoneOperation(
                    spaceId: h.spaceId,
                    actorDeviceId: actor.deviceId,
                    actorPublicKeyB64: actor.publicKeyB64,
                    operation: op,
                    nowMs: 2_000 + Int64(idx)
                )
                let revAfter = try h.doc().space.catalogRevision
                let logAfter = try h.doc().opLog.count
                let verified = try verify()
                check(
                    isApplied(outcome) && revAfter == revBefore + 1 && logAfter == logBefore + 1 && verified,
                    "Rust-format JSON command '\(label)' applies with exact revisions"
                )
            }

            // Strict unknown field rejection & target_item_id rules
            let badPayloads: [(String, SpaceOperationAction, String?, UInt64, String)] = [
                ("injected author_device_id", .createZone, nil, 0,
                 #"{"zone_id":"z-spoof","title":"S","board_position":{"x":0,"y":0,"width":10,"height":10,"z_index":1},"author_device_id":"evil"}"#),
                ("unknown nested board_position key", .createZone, nil, 0,
                 #"{"zone_id":"z-nest","title":"S","board_position":{"x":0,"y":0,"width":10,"height":10,"z_index":1,"extra":1}}"#),
                ("unknown nested world_origin key", .moveZone, nil, 3,
                 #"{"zone_id":"rz-b","base_zone_revision":3,"world_origin":{"x":1,"y":2,"z":3}}"#),
                ("unknown nested target_world_origin key", .putItemInZone, "json-card", 5,
                 #"{"target_zone_id":"rz-b","base_target_zone_revision":3,"target_world_origin":{"x":1,"y":2,"extra":0}}"#),
                ("unpaired expected_zone_id", .moveCanvasItem, "json-card", 5,
                 #"{"expected_zone_id":"rz-b","target_world_origin":{"x":1,"y":2}}"#),
                ("unpaired base_zone_revision", .moveCanvasItem, "json-card", 5,
                 #"{"base_zone_revision":3,"target_world_origin":{"x":1,"y":2}}"#),
                ("target_item_id forbidden on create_zone", .createZone, "json-card", 0,
                 #"{"zone_id":"z-tid","title":"T","board_position":{"x":0,"y":0,"width":10,"height":10,"z_index":1}}"#),
                ("target_item_id forbidden on rename_zone", .renameZone, "json-card", 3,
                 #"{"zone_id":"rz-b","base_zone_revision":3,"title":"T"}"#),
                ("target_item_id forbidden on move_zone", .moveZone, "json-card", 3,
                 #"{"zone_id":"rz-b","base_zone_revision":3,"world_origin":{"x":0,"y":0}}"#),
                ("target_item_id forbidden on dissolve_zone", .dissolveZone, "json-card", 3,
                 #"{"zone_id":"rz-b","base_zone_revision":3}"#),
            ]
            let beforeBad = try h.doc()
            for (idx, item) in badPayloads.enumerated() {
                let (label, action, targetId, baseRev, json) = item
                let op = try h.signRaw(
                    actor: h.organizer,
                    opId: "op-bad-json-\(idx)",
                    action: action,
                    targetItemId: targetId,
                    baseItemRevision: baseRev,
                    payloadJson: json,
                    nowMs: 2_500 + Int64(idx)
                )
                var rejected = false
                do {
                    _ = try h.sync.applyAuthenticatedZoneOperation(
                        spaceId: h.spaceId,
                        actorDeviceId: h.organizer.deviceId,
                        actorPublicKeyB64: h.organizer.publicKeyB64,
                        operation: op,
                        nowMs: 2_500 + Int64(idx)
                    )
                } catch SharedSpaceSyncError.invalidOperationPayload {
                    rejected = true
                }
                check(rejected, "rejects \(label)")
            }
            check(try h.doc() == beforeBad, "rejected zone payloads leave document unchanged")
        }

        // 3. Roles, ownership, spoofing, cross-space, and revocation
        do {
            let h = try SyncHarness()
            defer { h.cleanup() }
            try h.addNote(itemId: "org-card", authorId: h.organizer.deviceId, x: 10, y: 20, z: 2)
            _ = try h.applyCmd(actor: h.memberA, opId: "op-create-a", kind: .createZone(zoneId: "zone-a", title: "A Zone", boardPosition: zoneFrame(-40, 20)), nowMs: 2_000)
            _ = try h.applyCmd(actor: h.organizer, opId: "op-create-org", kind: .createZone(zoneId: "zone-org", title: "Org Zone", boardPosition: zoneFrame(300, -50)), nowMs: 2_010)
            check(try h.doc().canvasZone("zone-a")?.authorDeviceId == h.memberA.deviceId, "member creates zone with verified author")

            let beforeViewer = try h.doc()
            let viewerCmds: [SpaceZoneCommandKind] = [
                .createZone(zoneId: "zone-v", title: "V", boardPosition: zoneFrame(0, 0)),
                .renameZone(zoneId: "zone-a", baseZoneRevision: 1, title: "No"),
                .moveZone(zoneId: "zone-a", baseZoneRevision: 1, worldOrigin: SpaceCanvasPoint(x: 1, y: 2)),
                .dissolveZone(zoneId: "zone-a", baseZoneRevision: 1),
                .putItemInZone(itemId: "org-card", baseItemRevision: 1, targetZoneId: "zone-a", baseTargetZoneRevision: 1, targetWorldOrigin: nil),
                .moveCanvasItem(itemId: "org-card", baseItemRevision: 1, expectedZoneId: nil, baseZoneRevision: nil, targetWorldOrigin: SpaceCanvasPoint(x: 1, y: 2)),
                .transferItemZone(itemId: "org-card", baseItemRevision: 1, sourceZoneId: "zone-a", baseSourceZoneRevision: 1, targetZoneId: "zone-org", baseTargetZoneRevision: 1, targetWorldOrigin: nil),
                .extractItemFromZone(itemId: "org-card", baseItemRevision: 1, sourceZoneId: "zone-a", baseSourceZoneRevision: 1, targetWorldOrigin: nil),
            ]
            var viewerDenied = 0
            for (idx, kind) in viewerCmds.enumerated() {
                do {
                    _ = try h.applyCmd(actor: h.viewer, opId: "op-v-\(idx)", kind: kind, nowMs: 2_020)
                } catch SharedSpaceAccessError.unauthorizedRole {
                    viewerDenied += 1
                }
            }
            let afterViewer = try h.doc()
            check(viewerDenied == 8 && afterViewer == beforeViewer, "viewer denied on all 8 zone commands without mutation")

            var pendingDenied = false
            do {
                _ = try h.applyCmd(actor: h.pending, opId: "op-pend", kind: .moveZone(zoneId: "zone-a", baseZoneRevision: 1, worldOrigin: SpaceCanvasPoint(x: 0, y: 0)), nowMs: 2_030)
            } catch SharedSpaceAccessError.notAdmitted {
                pendingDenied = true
            }
            check(pendingDenied, "pending member denied on zone command")

            // Member A moves Organizer's zone and Organizer's card without changing author
            _ = try h.applyCmd(actor: h.memberA, opId: "op-mv-org-z", kind: .moveZone(zoneId: "zone-org", baseZoneRevision: 1, worldOrigin: SpaceCanvasPoint(x: 320, y: -40)), nowMs: 2_040)
            _ = try h.applyCmd(actor: h.memberA, opId: "op-put-org-c", kind: .putItemInZone(itemId: "org-card", baseItemRevision: 1, targetZoneId: "zone-a", baseTargetZoneRevision: 1, targetWorldOrigin: nil), nowMs: 2_050)
            check(try h.doc().items[0].authorDeviceId == h.organizer.deviceId, "moving shared card preserves original author")

            // Member B cannot rename or dissolve Member A's zone even with stale revision 999
            let beforeUnauth = try h.doc()
            var bDenied = 0
            for (idx, kind) in [
                SpaceZoneCommandKind.renameZone(zoneId: "zone-a", baseZoneRevision: 999, title: "Hijack"),
                SpaceZoneCommandKind.dissolveZone(zoneId: "zone-a", baseZoneRevision: 999),
            ].enumerated() {
                do {
                    _ = try h.applyCmd(actor: h.memberB, opId: "op-b-unauth-\(idx)", kind: kind, nowMs: 2_060)
                } catch SharedSpaceAccessError.unauthorizedRole {
                    bDenied += 1
                }
            }
            let afterUnauth = try h.doc()
            check(bDenied == 2 && afterUnauth == beforeUnauth, "member B denied rename/dissolve of member A's zone even with stale revision")

            // Member A renames own zone; Organizer moderates (renames and dissolves)
            _ = try h.applyCmd(actor: h.memberA, opId: "op-a-ren", kind: .renameZone(zoneId: "zone-a", baseZoneRevision: try h.zoneRev("zone-a"), title: "A Renamed"), nowMs: 2_070)
            _ = try h.applyCmd(actor: h.organizer, opId: "op-org-ren", kind: .renameZone(zoneId: "zone-a", baseZoneRevision: try h.zoneRev("zone-a"), title: "Moderated"), nowMs: 2_080)
            check(try h.doc().canvasZone("zone-a")?.title == "Moderated", "organizer moderates member zone title")

            // Authenticated actor mismatch & forged keypair claiming organizer
            let opByA = try SharedSpaceSyncEngine.signZoneCommand(
                identity: h.memberA,
                command: SpaceZoneCommand(opId: "op-mismatch", spaceId: h.spaceId, accessGeneration: try h.accessGen(), createdAtMs: 2_090, kind: .createZone(zoneId: "z-m", title: "M", boardPosition: zoneFrame(0, 0)))
            )
            var mismatchRejected = false
            do {
                _ = try h.sync.applyAuthenticatedZoneOperation(spaceId: h.spaceId, actorDeviceId: h.memberB.deviceId, actorPublicKeyB64: h.memberB.publicKeyB64, operation: opByA, nowMs: 2_090)
            } catch SharedSpaceAccessError.unauthorizedRole {
                mismatchRejected = true
            }
            check(mismatchRejected, "mismatched authenticated actor vs signed author rejected")

            let imposter = SharedSpaceDeviceIdentity(deviceId: h.organizer.deviceId)
            let imposterOp = try SharedSpaceSyncEngine.signZoneCommand(
                identity: imposter,
                command: SpaceZoneCommand(opId: "op-imp", spaceId: h.spaceId, accessGeneration: try h.accessGen(), createdAtMs: 2_100, kind: .createZone(zoneId: "z-imp", title: "Imp", boardPosition: zoneFrame(0, 0)))
            )
            var impKeyRejected = false
            do {
                _ = try h.sync.applyAuthenticatedZoneOperation(spaceId: h.spaceId, actorDeviceId: h.organizer.deviceId, actorPublicKeyB64: imposter.publicKeyB64, operation: imposterOp, nowMs: 2_100)
            } catch SharedSpaceAccessError.unauthorizedRole {
                impKeyRejected = true
            }
            var impSigRejected = false
            do {
                _ = try h.sync.applySignedOperation(spaceId: h.spaceId, operation: imposterOp, nowMs: 2_100)
            } catch SharedSpaceCryptoError.invalidSignature {
                impSigRejected = true
            }
            check(impKeyRejected && impSigRejected, "forged keypair claiming organizer rejected")

            // Cross-space command rejected without mutating either space
            let h2 = try SyncHarness()
            defer { h2.cleanup() }
            let doc1Before = try h.doc()
            let doc2Before = try h2.doc()
            var crossRejected = false
            do {
                _ = try h2.sync.applyZoneCommand(
                    spaceId: h2.spaceId,
                    actor: h.memberA,
                    command: SpaceZoneCommand(opId: "op-cross", spaceId: h.spaceId, accessGeneration: try h.accessGen(), createdAtMs: 2_110, kind: .createZone(zoneId: "z-cross", title: "Cross", boardPosition: zoneFrame(0, 0))),
                    nowMs: 2_110
                )
            } catch SharedSpaceCryptoError.wrongSpace {
                crossRejected = true
            }
            let doc1After = try h.doc()
            let doc2After = try h2.doc()
            check(crossRejected && doc1After == doc1Before && doc2After == doc2Before, "cross-space command rejected without mutation")

            // Revocation blocks old-gen retry and new-gen op
            let oldGenOp = try SharedSpaceSyncEngine.signZoneCommand(
                identity: h.memberA,
                command: SpaceZoneCommand(opId: "op-a-ren", spaceId: h.spaceId, accessGeneration: try h.accessGen(), createdAtMs: 2_070, kind: .renameZone(zoneId: "zone-a", baseZoneRevision: 2, title: "A Renamed"))
            )
            try h.access.denyOrRevokeMember(spaceId: h.spaceId, actorDeviceId: h.organizer.deviceId, targetDeviceId: h.memberA.deviceId, nowMs: 2_120)
            var staleGenRejected = false
            do {
                _ = try h.sync.applyAuthenticatedZoneOperation(spaceId: h.spaceId, actorDeviceId: h.memberA.deviceId, actorPublicKeyB64: h.memberA.publicKeyB64, operation: oldGenOp, nowMs: 2_130)
            } catch SharedSpaceAccessError.staleAccessGeneration {
                staleGenRejected = true
            }
            var revokedDenied = false
            do {
                _ = try h.applyCmd(actor: h.memberA, opId: "op-after-rev", kind: .moveZone(zoneId: "zone-org", baseZoneRevision: try h.zoneRev("zone-org"), worldOrigin: SpaceCanvasPoint(x: 0, y: 0)), nowMs: 2_130)
            } catch SharedSpaceAccessError.notAdmitted {
                revokedDenied = true
            }
            check(staleGenRejected && revokedDenied, "revoked member blocked on old-gen retry and new op")
        }

        // 4. Paused, expired, closed rooms + preserved invites/bindings/owners
        do {
            let h = try SyncHarness(mode: .board)
            defer { h.cleanup() }
            let invitesBefore = try h.doc().invites
            _ = try h.applyCmd(actor: h.organizer, opId: "op-c1", kind: .createZone(zoneId: "z1", title: "Media", boardPosition: zoneFrame(-10, 20)), nowMs: 2_000)
            let binding = SpaceLocalFileBinding(
                itemId: "file-1",
                spaceId: h.spaceId,
                localPath: "/tmp/shot.png",
                volumeIdentifier: "vol",
                volumeName: "Main",
                expectedSizeBytes: 1234,
                expectedModifiedAtMs: 1,
                verifiedContentVersion: "v1-1234-1",
                bookmarkB64: nil,
                readable: true,
                lastCheckedAtMs: 1_100
            )
            try h.store.saveLocalBindings([binding], spaceId: h.spaceId)
            let reopened = try SharedSpaceStore(directoryURL: h.dir)
            let reloadedDoc = try reopened.loadSpaceDocument(spaceId: h.spaceId)
            let reloadedBindings = try reopened.loadLocalBindings(spaceId: h.spaceId)
            check(
                reloadedDoc?.invites == invitesBefore && reloadedBindings == [binding],
                "zone ops preserve invites and local bindings across store reopen"
            )

            try h.access.setPaused(true, spaceId: h.spaceId, actorDeviceId: h.organizer.deviceId, nowMs: 2_050)
            var pausedErr = false
            do {
                _ = try h.applyCmd(actor: h.organizer, opId: "op-paused", kind: .moveZone(zoneId: "z1", baseZoneRevision: 1, worldOrigin: SpaceCanvasPoint(x: 0, y: 0)), nowMs: 2_060)
            } catch SharedSpaceAccessError.spacePaused {
                pausedErr = true
            }
            check(pausedErr, "paused room rejects zone ops with .spacePaused")

            try h.access.setPaused(false, spaceId: h.spaceId, actorDeviceId: h.organizer.deviceId, nowMs: 2_070)
            let exp = try h.doc().space.expiresAtMs!
            var expErr = false
            do {
                _ = try h.applyCmd(actor: h.organizer, opId: "op-exp", kind: .moveZone(zoneId: "z1", baseZoneRevision: 1, worldOrigin: SpaceCanvasPoint(x: 0, y: 0)), nowMs: exp)
            } catch SharedSpaceAccessError.spaceExpired {
                expErr = true
            }
            check(expErr, "expired room rejects zone ops with .spaceExpired")

            try h.store.recordTombstone(SpaceClosedTombstone(spaceId: h.spaceId, closedAtMs: exp + 1, accessGeneration: (try h.accessGen()) + 1, reason: "closed"))
            var closedErr = false
            do {
                _ = try h.applyCmd(actor: h.organizer, opId: "op-closed", kind: .moveZone(zoneId: "z1", baseZoneRevision: 1, worldOrigin: SpaceCanvasPoint(x: 0, y: 0)), nowMs: exp + 2)
            } catch SharedSpaceAccessError.spaceClosed {
                closedErr = true
            }
            check(closedErr, "closed room rejects zone ops with .spaceClosed")
        }

        // 5. Old move_item and guest SPACE_MOVE protections
        do {
            let h = try SyncHarness()
            defer { h.cleanup() }
            try h.addNote(itemId: "card-1", authorId: h.organizer.deviceId, x: 20, y: 30, z: 2)
            _ = try h.applyCmd(actor: h.organizer, opId: "op-z1", kind: .createZone(zoneId: "z1", title: "Z1", boardPosition: zoneFrame(0, 0)), nowMs: 2_000)
            _ = try h.applyCmd(actor: h.organizer, opId: "op-put", kind: .putItemInZone(itemId: "card-1", baseItemRevision: 1, targetZoneId: "z1", baseTargetZoneRevision: 1, targetWorldOrigin: nil), nowMs: 2_010)
            let before = try h.doc()
            let cRev = try h.itemRev("card-1")

            let movePosJSON = String(decoding: try JSONEncoder().encode(SharedSpaceMoveItemPayload(parentFolderId: nil, boardPosition: SpaceBoardPosition(x: 99, y: 99, width: 240, height: 160, zIndex: 2))), as: UTF8.self)
            let orgMove = try h.signRaw(actor: h.organizer, opId: "op-old-mv", action: .moveItem, targetItemId: "card-1", baseItemRevision: cRev, payloadJson: movePosJSON, nowMs: 2_020)
            var oldMoveRejected = false
            do {
                _ = try h.sync.applySignedOperation(spaceId: h.spaceId, operation: orgMove, nowMs: 2_020)
            } catch SharedSpaceSyncError.invalidOperationPayload {
                oldMoveRejected = true
            }
            let guestMove = try h.signRaw(actor: h.memberA, opId: "op-g-zoned", action: .moveItem, targetItemId: "card-1", baseItemRevision: cRev, payloadJson: movePosJSON, nowMs: 2_025)
            let guestZoneOp = try SharedSpaceSyncEngine.signZoneCommand(
                identity: h.memberA,
                command: SpaceZoneCommand(opId: "op-g-zone", spaceId: h.spaceId, accessGeneration: try h.accessGen(), createdAtMs: 2_030, kind: .moveZone(zoneId: "z1", baseZoneRevision: 2, worldOrigin: SpaceCanvasPoint(x: 10, y: 10)))
            )
            let r1 = try h.access.applyGuestMove(spaceId: h.spaceId, deviceId: h.memberA.deviceId, operation: guestMove, nowMs: 2_025)
            let r2 = try h.access.applyGuestMove(spaceId: h.spaceId, deviceId: h.memberA.deviceId, operation: guestZoneOp, nowMs: 2_030)
            let docMatches = (try h.doc()) == before
            check(oldMoveRejected && r1 == "denied" && r2 == "denied" && docMatches,
                  "old move_item and guest SPACE_MOVE reject zoned cards and zone actions")

            let folderOnlyJSON = String(decoding: try JSONEncoder().encode(SharedSpaceMoveItemPayload(parentFolderId: "folder-moved", boardPosition: nil)), as: UTF8.self)
            let folderMove = try h.signRaw(actor: h.organizer, opId: "op-folder-only", action: .moveItem, targetItemId: "card-1", baseItemRevision: cRev, payloadJson: folderOnlyJSON, nowMs: 2_040)
            let folderOutcome = try h.sync.applySignedOperation(spaceId: h.spaceId, operation: folderMove, nowMs: 2_040)
            let updated = try h.doc()
            check(
                isApplied(folderOutcome)
                    && updated.items[0].parentFolderId == "folder-moved"
                    && updated.items[0].zoneId == "z1"
                    && updated.items[0].boardPosition == before.items[0].boardPosition,
                "folder-only move_item succeeds on zoned card without touching zone or position"
            )
        }

        // 6. Conflicts in both orders, transfer dual-bump, dissolve invalidation, and dedup
        do {
            // Order A: MoveZone first, stale MoveCanvasItem conflicts
            let hA = try SyncHarness()
            defer { hA.cleanup() }
            try hA.addNote(itemId: "card-1", authorId: hA.organizer.deviceId, x: 50, y: 60, z: 2)
            _ = try hA.applyCmd(actor: hA.organizer, opId: "op-z1", kind: .createZone(zoneId: "z1", title: "Z1", boardPosition: zoneFrame(0, 0)), nowMs: 2_000)
            _ = try hA.applyCmd(actor: hA.organizer, opId: "op-put", kind: .putItemInZone(itemId: "card-1", baseItemRevision: 1, targetZoneId: "z1", baseTargetZoneRevision: 1, targetWorldOrigin: nil), nowMs: 2_010)
            let zA = try hA.zoneRev("z1"), cA = try hA.itemRev("card-1")
            _ = try hA.applyCmd(actor: hA.memberA, opId: "op-mv-z", kind: .moveZone(zoneId: "z1", baseZoneRevision: zA, worldOrigin: SpaceCanvasPoint(x: 100, y: 50)), nowMs: 2_020)
            let afterZA = try hA.doc()
            let conflictA = try hA.applyCmd(actor: hA.memberB, opId: "op-mv-c-stale", kind: .moveCanvasItem(itemId: "card-1", baseItemRevision: cA, expectedZoneId: "z1", baseZoneRevision: zA, targetWorldOrigin: SpaceCanvasPoint(x: 75, y: 80)), nowMs: 2_030)
            let hADocAfter = try hA.doc()
            check(
                conflictA == .zoneConflict(zoneId: "z1", serverZoneRevision: zA + 1, itemId: "card-1", serverItemRevision: cA, serverItemZoneId: "z1")
                    && hADocAfter == afterZA,
                "conflict order A: move_zone wins, stale move_canvas_item returns .zoneConflict"
            )

            // Order B: MoveCanvasItem first, stale MoveZone conflicts
            let hB = try SyncHarness()
            defer { hB.cleanup() }
            try hB.addNote(itemId: "card-1", authorId: hB.organizer.deviceId, x: 50, y: 60, z: 2)
            _ = try hB.applyCmd(actor: hB.organizer, opId: "op-z1", kind: .createZone(zoneId: "z1", title: "Z1", boardPosition: zoneFrame(0, 0)), nowMs: 2_000)
            _ = try hB.applyCmd(actor: hB.organizer, opId: "op-put", kind: .putItemInZone(itemId: "card-1", baseItemRevision: 1, targetZoneId: "z1", baseTargetZoneRevision: 1, targetWorldOrigin: nil), nowMs: 2_010)
            let zB = try hB.zoneRev("z1"), cB = try hB.itemRev("card-1")
            _ = try hB.applyCmd(actor: hB.memberB, opId: "op-mv-c", kind: .moveCanvasItem(itemId: "card-1", baseItemRevision: cB, expectedZoneId: "z1", baseZoneRevision: zB, targetWorldOrigin: SpaceCanvasPoint(x: 75, y: 80)), nowMs: 2_020)
            let afterCB = try hB.doc()
            let conflictB = try hB.applyCmd(actor: hB.memberA, opId: "op-mv-z-stale", kind: .moveZone(zoneId: "z1", baseZoneRevision: zB, worldOrigin: SpaceCanvasPoint(x: 100, y: 50)), nowMs: 2_030)
            let hBDocAfter = try hB.doc()
            check(
                conflictB == .zoneConflict(zoneId: "z1", serverZoneRevision: zB + 1, itemId: nil, serverItemRevision: nil, serverItemZoneId: nil)
                    && hBDocAfter == afterCB,
                "conflict order B: move_canvas_item wins, stale move_zone returns .zoneConflict"
            )

            // Transfer bumps both zones and item; dedup + op_id collision
            _ = try hB.applyCmd(actor: hB.organizer, opId: "op-z2", kind: .createZone(zoneId: "z2", title: "Z2", boardPosition: zoneFrame(500, 0)), nowMs: 2_040)
            let preZ1 = try hB.zoneRev("z1"), preZ2 = try hB.zoneRev("z2"), preC = try hB.itemRev("card-1")
            let transferKind = SpaceZoneCommandKind.transferItemZone(itemId: "card-1", baseItemRevision: preC, sourceZoneId: "z1", baseSourceZoneRevision: preZ1, targetZoneId: "z2", baseTargetZoneRevision: preZ2, targetWorldOrigin: nil)
            _ = try hB.applyCmd(actor: hB.memberA, opId: "op-xfer", kind: transferKind, nowMs: 2_050)
            let afterXfer = try hB.doc()
            let staleZ1 = try hB.applyCmd(actor: hB.organizer, opId: "op-stale-z1", kind: .renameZone(zoneId: "z1", baseZoneRevision: preZ1, title: "S1"), nowMs: 2_060)
            let staleZ2 = try hB.applyCmd(actor: hB.organizer, opId: "op-stale-z2", kind: .moveZone(zoneId: "z2", baseZoneRevision: preZ2, worldOrigin: SpaceCanvasPoint(x: 600, y: 10)), nowMs: 2_070)
            let dup = try hB.applyCmd(actor: hB.memberA, opId: "op-xfer", kind: transferKind, nowMs: 2_050)
            for _ in 0..<8 {
                let retry = try hB.applyCmd(actor: hB.memberA, opId: "op-xfer", kind: transferKind, nowMs: 2_050)
                check(retry == dup, "re-encoded transfer retry preserves the original sequence")
            }
            var idCollision = false
            do {
                _ = try hB.applyCmd(actor: hB.memberA, opId: "op-xfer", kind: .renameZone(zoneId: "z1", baseZoneRevision: preZ1 + 1, title: "Collision"), nowMs: 2_050)
            } catch SharedSpaceSyncError.invalidOperationPayload {
                idCollision = true
            }
            let z1Now = try hB.zoneRev("z1")
            let z2Now = try hB.zoneRev("z2")
            let cNow = try hB.itemRev("card-1")
            let hBXferAfter = try hB.doc()
            check(
                z1Now == preZ1 + 1
                    && z2Now == preZ2 + 1
                    && cNow == preC + 1
                    && staleZ1 == .zoneConflict(zoneId: "z1", serverZoneRevision: preZ1 + 1, itemId: nil, serverItemRevision: nil, serverItemZoneId: nil)
                    && staleZ2 == .zoneConflict(zoneId: "z2", serverZoneRevision: preZ2 + 1, itemId: nil, serverItemRevision: nil, serverItemZoneId: nil)
                    && { if case .duplicate = dup { return true }; return false }()
                    && idCollision
                    && hBXferAfter == afterXfer,
                "transfer invalidates both zones, retries dedup cleanly, and op_id reuse fails"
            )

            // Dissolve invalidates concurrent move and preserves deleted item revision/timestamp
            var delDoc = try hB.doc()
            delDoc.items.append(
                SpaceItem(
                    itemId: "del-in-z2", spaceId: hB.spaceId, kind: .note, authorDeviceId: hB.organizer.deviceId,
                    parentFolderId: nil, title: "Gone", noteText: "Gone", linkURL: nil, file: nil,
                    boardPosition: SpaceBoardPosition(x: 10, y: 10, width: 100, height: 80, zIndex: 9),
                    zoneId: "z2", revision: 7, createdAtMs: 1_000, updatedAtMs: 1_234, deleted: true
                )
            )
            try hB.store.saveSpaceDocument(delDoc)
            let z2Rev = try hB.zoneRev("z2"), cRev = try hB.itemRev("card-1")
            _ = try hB.applyCmd(actor: hB.organizer, opId: "op-dissolve", kind: .dissolveZone(zoneId: "z2", baseZoneRevision: z2Rev), nowMs: 2_080)
            let afterDissolve = try hB.doc()
            let delAfter = afterDissolve.items.first { $0.itemId == "del-in-z2" }!
            let postDissolveConflict = try hB.applyCmd(actor: hB.memberA, opId: "op-post-diss", kind: .moveCanvasItem(itemId: "card-1", baseItemRevision: cRev, expectedZoneId: "z2", baseZoneRevision: z2Rev, targetWorldOrigin: SpaceCanvasPoint(x: 1, y: 2)), nowMs: 2_090)
            let postDissDoc = try hB.doc()
            check(
                delAfter.deleted && delAfter.zoneId == nil && delAfter.revision == 7 && delAfter.updatedAtMs == 1_234
                    && postDissolveConflict == .zoneConflict(zoneId: "z2", serverZoneRevision: nil, itemId: "card-1", serverItemRevision: cRev + 1, serverItemZoneId: nil)
                    && postDissDoc == afterDissolve,
                "dissolve preserves deleted tombstone rev/timestamp and invalidates concurrent move"
            )
        }

        // 7. Moving a zone with 100 cards = 1 op, 1 catalog rev, untouched card local pos/rev/updatedAtMs
        do {
            let h = try SyncHarness()
            defer { h.cleanup() }
            var d = try (try h.doc()).migratedToCanvas()
            try d.createZone(zoneId: "z-bulk", title: "Bulk 100", authorDeviceId: h.organizer.deviceId, boardPosition: zoneFrame(-50, 25))
            for i in 0..<100 {
                d.items.append(
                    SpaceItem(
                        itemId: String(format: "bulk-%03d", i),
                        spaceId: h.spaceId,
                        kind: .note,
                        authorDeviceId: i % 2 == 0 ? h.organizer.deviceId : h.memberB.deviceId,
                        parentFolderId: "folder-bulk",
                        title: String(format: "Card %03d", i),
                        noteText: "Body \(i)",
                        linkURL: nil,
                        file: nil,
                        boardPosition: SpaceBoardPosition(x: Double(i) * 1.5 - 20, y: Double(i) * 0.75 + 10, width: 240, height: 160, zIndex: i + 1),
                        zoneId: "z-bulk",
                        revision: 3,
                        createdAtMs: 1_500 + Int64(i),
                        updatedAtMs: 1_500 + Int64(i),
                        deleted: false
                    )
                )
            }
            try h.store.saveSpaceDocument(d)
            let revBefore = d.space.catalogRevision
            let logBefore = d.opLog.count
            let beforeTuples = d.items.map { ($0.itemId, $0.boardPosition, $0.revision, $0.updatedAtMs) }

            let dx = 175.5, dy = -60.25
            let outcome = try h.applyCmd(actor: h.memberA, opId: "op-bulk-100", kind: .moveZone(zoneId: "z-bulk", baseZoneRevision: 1, worldOrigin: SpaceCanvasPoint(x: -50 + dx, y: 25 + dy)), nowMs: 3_000)
            let reopened = try SharedSpaceStore(directoryURL: h.dir)
            let after = try reopened.loadSpaceDocument(spaceId: h.spaceId)!
            var allCardsMatch = after.items.count == 100
            for (idx, item) in after.items.enumerated() {
                let b = beforeTuples[idx]
                let world = after.worldPosition(for: item)
                if item.itemId != b.0 || item.boardPosition != b.1 || item.revision != b.2 || item.updatedAtMs != b.3
                    || world?.x != -50 + dx + (Double(idx) * 1.5 - 20)
                    || world?.y != 25 + dy + (Double(idx) * 0.75 + 10) {
                    allCardsMatch = false
                    break
                }
            }
            check(
                outcome == .applied(sequence: 1, catalogRevision: revBefore + 1)
                    && after.space.catalogRevision == revBefore + 1
                    && after.opLog.count == logBefore + 1
                    && after.canvasZone("z-bulk")?.revision == 2
                    && allCardsMatch,
                "move_zone with 100 cards commits 1 op & 1 rev while keeping local positions, revisions, and timestamps unchanged"
            )
        }

        // 8. Write failure leaves persisted doc unchanged and leaves zero .tmp files
        do {
            let h = try SyncHarness()
            defer { h.cleanup() }
            _ = try h.applyCmd(actor: h.organizer, opId: "op-z-wf", kind: .createZone(zoneId: "z1", title: "Original", boardPosition: zoneFrame(0, 0)), nowMs: 2_000)
            let before = try h.doc()
            let spacesDir = h.dir.appendingPathComponent("spaces", isDirectory: true)
            let docURL = spacesDir.appendingPathComponent("\(h.spaceId).json", isDirectory: false)
            // Use UF_IMMUTABLE on the destination file so writeJSONAtomic reaches temp-file creation
            // and Darwin.rename failure (SecureFiles.ensurePrivateDirectory resets 0o500 -> 0o700).
            check(Darwin.chflags(docURL.path, UInt32(UF_IMMUTABLE)) == 0, "set UF_IMMUTABLE on space document for write-failure test")
            defer { _ = Darwin.chflags(docURL.path, 0) }

            var writeFailed = false
            do {
                _ = try h.applyCmd(actor: h.organizer, opId: "op-wf-fail", kind: .renameZone(zoneId: "z1", baseZoneRevision: 1, title: "Should Fail"), nowMs: 2_010)
            } catch SharedSpaceStoreError.ioFailed {
                writeFailed = true
            }
            let cleared = Darwin.chflags(docURL.path, 0) == 0
            let reopened = try SharedSpaceStore(directoryURL: h.dir)
            let reloadedAfterFail = try reopened.loadSpaceDocument(spaceId: h.spaceId)
            let entries = try FileManager.default.contentsOfDirectory(atPath: spacesDir.path)
            check(
                cleared
                    && writeFailed
                    && reloadedAfterFail == before
                    && entries.allSatisfy { !$0.contains(".tmp") },
                "write failure leaves persisted document intact with zero .tmp files"
            )
        }

        // The same file metadata decoder is used for snapshots and create_item.
        do {
            let base = #"{"source_device_id":"owner","display_name":"a","relative_path":"a","size_bytes":1,"mime_type":"text/plain","content_version":"v1","availability":"available"}"#
            let decoder = JSONDecoder()
            _ = try decoder.decode(SpaceFileMetadata.self, from: Data(base.utf8))
            for (key, value) in [("thumbnail_bytes", -1), ("thumbnail_width", -1), ("thumbnail_height", -1),
                                 ("thumbnail_width", 4294967296), ("thumbnail_height", 4294967296)] {
                let json = String(base.dropLast()) + ",\"\(key)\":\(value)}"
                check((try? decoder.decode(SpaceFileMetadata.self, from: Data(json.utf8))) == nil,
                      "reject out-of-range \(key) = \(value)")
            }
        }

        // 9. Client replica applies valid zone deltas and demands snapshot on gap/corrupt/lifecycle ops
        do {
            let h = try SyncHarness()
            defer { h.cleanup() }
            let pages = try h.sync.buildAllSnapshotPages(spaceId: h.spaceId, requesterDeviceId: h.memberA.deviceId, nowMs: 2_000)
            let replica = SharedSpaceClientReplica()
            try replica.applySnapshotPages(pages)
            check(replica.isSynchronized && !replica.requiresSnapshot && replica.lastSequence == 0,
                  "replica is synchronized after snapshot with real sequence 0")

            var zoneOp = try SharedSpaceSyncEngine.signZoneCommand(
                identity: h.organizer,
                command: SpaceZoneCommand(opId: "op-rep-zone", spaceId: h.spaceId, accessGeneration: try h.accessGen(), createdAtMs: 2_010, kind: .createZone(zoneId: "zr", title: "ZR", boardPosition: zoneFrame(0, 0)))
            )
            zoneOp.sequence = 1
            let appliedZone = replica.applyDeltaOperation(zoneOp)
            check(
                appliedZone == .applied && replica.isSynchronized && replica.lastSequence == 1 && replica.canvasZone("zr") != nil,
                "replica applies valid create_zone delta and advances sequence"
            )
            let dupZone = replica.applyDeltaOperation(zoneOp)
            check(dupZone == .duplicate && replica.lastSequence == 1, "replica deduplicates identical zone delta")

            var lifecycleOp = try h.signRaw(actor: h.organizer, opId: "op-rep-role", action: .setMemberRole, targetItemId: nil, baseItemRevision: 0, payloadJson: "{}", nowMs: 2_015)
            lifecycleOp.sequence = 2
            let lcOutcome = replica.applyDeltaOperation(lifecycleOp)
            var followUp = try h.signRaw(actor: h.organizer, opId: "op-rep-after", action: .updateNote, targetItemId: "none", baseItemRevision: 1, payloadJson: #"{"note_text":"x"}"#, nowMs: 2_020)
            followUp.sequence = 3
            replica.applyDeltaOperation(followUp)
            let isSnapReq: Bool = { if case .snapshotRequired = lcOutcome { return true }; return false }()
            check(
                isSnapReq && !replica.isSynchronized && replica.requiresSnapshot && replica.lastSequence == 1 && !replica.appliedOpIds.contains("op-rep-role"),
                "replica marks requiresSnapshot and stops advancing sequence on lifecycle op"
            )
            var refreshedPages = pages
            var updatedSpace = refreshedPages[0].space
            updatedSpace.catalogRevision = replica.space!.catalogRevision
            refreshedPages[0] = SpaceSnapshotPage(
                protocolVersion: refreshedPages[0].protocolVersion,
                space: updatedSpace,
                members: refreshedPages[0].members,
                pageIndex: refreshedPages[0].pageIndex,
                totalPages: refreshedPages[0].totalPages,
                snapshotSequence: 1,
                canvas: replica.canvas,
                items: refreshedPages[0].items
            )
            try replica.applySnapshotPages(refreshedPages)
            check(replica.isSynchronized && !replica.requiresSnapshot && replica.lastSequence == 1,
                  "replica recovers synchronized state after snapshot replacement")
        }
    }

    private static func verifyCanvasZonesSnapshots(check: (Bool, String) -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VerifyStage7ZonesSnap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SharedSpaceStore(directoryURL: dir)
        let access = SharedSpaceAccessController(store: store)
        let sync = SharedSpaceSyncEngine(store: store, access: access)
        let organizer = SharedSpaceDeviceIdentity()
        let member = SharedSpaceDeviceIdentity()
        let created = try access.createSpace(
            title: "Snap Canvas Room",
            mode: .folder,
            organizerIdentity: organizer,
            organizerDisplayName: "Organizer",
            nowMs: 1_000
        )
        let spaceId = created.document.space.spaceId
        try access.submitJoinRequest(
            spaceId: spaceId,
            inviteId: created.inviteLink.inviteId,
            providedSecretHashHex: created.inviteLink.inviteSecretHashHex,
            deviceId: member.deviceId,
            publicKeyB64: member.publicKeyB64,
            displayName: "Member",
            isTemporaryGuest: false,
            nowMs: 1_010
        )
        try access.admitPendingMember(
            spaceId: spaceId,
            actorDeviceId: organizer.deviceId,
            targetDeviceId: member.deviceId,
            assignedRole: .member,
            nowMs: 1_020
        )

        // 1. Real snapshot_sequence != catalog_revision (0 vs 1 initially, and still 0 after revoke bump)
        let emptyPages = try sync.buildAllSnapshotPages(spaceId: spaceId, requesterDeviceId: organizer.deviceId, nowMs: 1_030)
        check(
            emptyPages.count == 1
                && emptyPages[0].snapshotSequence == 0
                && emptyPages[0].space.catalogRevision == 1
                && emptyPages[0].canvas == nil,
            "initial snapshot uses real sequence 0 (not catalogRevision 1)"
        )
        let authEmpty = try access.authorizedSnapshot(spaceId: spaceId, requesterDeviceId: organizer.deviceId, pageIndex: 0, nowMs: 1_030)
        check(authEmpty.snapshotSequence == 0 && authEmpty.canvas == nil, "authorizedSnapshot uses real sequence 0")

        // Empty canvas layout preserved across build -> JSON -> replica
        var d0 = try store.loadSpaceDocument(spaceId: spaceId)!
        d0.canvas = SpaceCanvasLayout(schemaVersion: 1, zones: [])
        try store.saveSpaceDocument(d0)
        let emptyCanvasPages = try sync.buildAllSnapshotPages(spaceId: spaceId, requesterDeviceId: member.deviceId, nowMs: 1_040)
        let decodedEmptyCanvas = try JSONDecoder().decode([SpaceSnapshotPage].self, from: JSONEncoder().encode(emptyCanvasPages))
        let rEmpty = SharedSpaceClientReplica()
        try rEmpty.applySnapshotPages(decodedEmptyCanvas)
        check(
            rEmpty.canvas == SpaceCanvasLayout(schemaVersion: 1, zones: [])
                && rEmpty.lastSequence == 0
                && rEmpty.isSynchronized,
            "empty canvas layout preserved across snapshot JSON round-trip"
        )

        // 2. Seed zones (including empty zone) + items + file binding + secret isolation
        var doc = try store.loadSpaceDocument(spaceId: spaceId)!
        doc.items.append(
            SpaceItem(
                itemId: "snap-note-1", spaceId: spaceId, kind: .note, authorDeviceId: organizer.deviceId,
                parentFolderId: "folder-a", title: "Note 1", noteText: "Body 1", linkURL: nil, file: nil,
                boardPosition: SpaceBoardPosition(x: 15.5, y: -25.25, width: 240, height: 160, zIndex: 2),
                zoneId: "zone-a", revision: 2, createdAtMs: 1_100, updatedAtMs: 1_100, deleted: false
            )
        )
        doc.items.append(
            SpaceItem(
                itemId: "snap-file-1", spaceId: spaceId, kind: .file, authorDeviceId: member.deviceId,
                parentFolderId: nil, title: "clip.mov", noteText: nil, linkURL: nil,
                file: SpaceFileMetadata(
                    sourceDeviceId: member.deviceId, displayName: "clip.mov", relativePath: "media/clip.mov",
                    sizeBytes: 1024, mimeType: "video/quicktime", contentVersion: "v1-1024-1", sha256Hex: nil,
                    availability: .available, thumbnailRef: nil, thumbnailWidth: nil, thumbnailHeight: nil, thumbnailBytes: nil
                ),
                boardPosition: SpaceBoardPosition(x: -10, y: 20, width: 260, height: 180, zIndex: 3),
                zoneId: nil, revision: 1, createdAtMs: 1_110, updatedAtMs: 1_110, deleted: false
            )
        )
        doc.canvas = SpaceCanvasLayout(
            schemaVersion: 1,
            zones: [
                SpaceCanvasZone(
                    zoneId: "zone-empty", title: "Empty Zone", authorDeviceId: organizer.deviceId,
                    revision: 1, boardPosition: SpaceBoardPosition(x: 500, y: -120.5, width: 320, height: 220, zIndex: 1)
                ),
                SpaceCanvasZone(
                    zoneId: "zone-a", title: "Zone A", authorDeviceId: member.deviceId,
                    revision: 4, boardPosition: SpaceBoardPosition(x: -100.25, y: 40.5, width: 400, height: 300, zIndex: 2)
                ),
            ]
        )
        doc.compactedThroughSequence = 12
        doc.space.catalogRevision = 20
        try store.saveSpaceDocument(doc)
        let privatePath = "/Users/private/secret/clip.mov"
        try store.saveLocalBindings([
            SpaceLocalFileBinding(
                itemId: "snap-file-1", spaceId: spaceId, localPath: privatePath,
                volumeIdentifier: "vol-secret", volumeName: "SecretVol", expectedSizeBytes: 1024,
                expectedModifiedAtMs: 1, verifiedContentVersion: "v1-1024-1", bookmarkB64: nil,
                readable: true, lastCheckedAtMs: 1_110
            )
        ], spaceId: spaceId)

        // Multi-page packing with small snapshotPageSize = 1 so zones & items span 4 pages
        let smallLimits = SharedSpaceLimits(
            protocolVersion: 1, schemaVersion: 1,
            defaultBoardLifetimeSeconds: 86_400, minBoardLifetimeSeconds: 3_600, maxBoardLifetimeSeconds: 604_800,
            transferLeaseTTLSeconds: 120, presenceTimeoutSeconds: 30, maxParticipants: 32,
            maxConcurrentTransfersPerPeer: 2, maxConcurrentTransfersTotal: 6, maxItemsPerSpace: 20_000,
            snapshotPageSize: 1, maxSnapshotPageBytes: 524_288, maxMessageBytes: 262_144,
            maxNoteBytes: 32_768, maxTitleBytes: 256, maxURLBytes: 2_048, maxDeviceNameBytes: 128,
            maxThumbnailBytes: 131_072, maxThumbnailSidePx: 320, maxOpLogEntries: 50_000,
            inviteRateLimitWindowSeconds: 60, inviteRateLimitMaxAttempts: 10
        )
        let smallSync = SharedSpaceSyncEngine(store: store, access: access, limits: smallLimits)
        let pages = try smallSync.buildAllSnapshotPages(spaceId: spaceId, requesterDeviceId: member.deviceId, nowMs: 1_200)
        let rawPagesStr = String(decoding: try JSONEncoder().encode(pages), as: UTF8.self)
        let emittedZoneIds = pages.flatMap { $0.canvas?.zones.map(\.zoneId) ?? [] }
        check(
            pages.count == 4
                && emittedZoneIds == ["zone-empty", "zone-a"]
                && pages.allSatisfy { $0.snapshotSequence == 12 && $0.space.catalogRevision == 20 }
                && !rawPagesStr.contains(privatePath)
                && !rawPagesStr.contains("vol-secret")
                && !rawPagesStr.contains("invite_id"),
            "multi-page snapshot emits each zone once, keeps real sequence 12, and leaks zero private data"
        )

        let replica = SharedSpaceClientReplica(limits: smallLimits)
        try replica.applySnapshotPages(pages)
        let restoredNote = replica.itemsById["snap-note-1"]!
        let restoredWorld = replica.worldPosition(for: restoredNote)
        check(
            replica.isSynchronized
                && replica.lastSequence == 12
                && replica.canvasZone("zone-empty") != nil
                && replica.canvasZone("zone-a")?.revision == 4
                && restoredNote.boardPosition?.x == 15.5
                && restoredNote.boardPosition?.y == -25.25
                && restoredWorld?.x == -84.75
                && restoredWorld?.y == 15.25,
            "replica restores multi-page snapshot with empty zone, local coords, revisions, and worldPosition"
        )

        // Byte-limit single oversized zone & item return .pageTooLarge
        let tinyZoneLimits = SharedSpaceLimits(
            protocolVersion: 1, schemaVersion: 1,
            defaultBoardLifetimeSeconds: 86_400, minBoardLifetimeSeconds: 3_600, maxBoardLifetimeSeconds: 604_800,
            transferLeaseTTLSeconds: 120, presenceTimeoutSeconds: 30, maxParticipants: 32,
            maxConcurrentTransfersPerPeer: 2, maxConcurrentTransfersTotal: 6, maxItemsPerSpace: 20_000,
            snapshotPageSize: 250, maxSnapshotPageBytes: 256, maxMessageBytes: 262_144,
            maxNoteBytes: 32_768, maxTitleBytes: 256, maxURLBytes: 2_048, maxDeviceNameBytes: 128,
            maxThumbnailBytes: 131_072, maxThumbnailSidePx: 320, maxOpLogEntries: 50_000,
            inviteRateLimitWindowSeconds: 60, inviteRateLimitMaxAttempts: 10
        )
        let tinySync = SharedSpaceSyncEngine(store: store, access: access, limits: tinyZoneLimits)
        var pageTooLargeCaught = false
        do {
            _ = try tinySync.buildAllSnapshotPages(spaceId: spaceId, requesterDeviceId: member.deviceId, nowMs: 1_210)
        } catch SharedSpaceSyncError.pageTooLarge {
            pageTooLargeCaught = true
        }
        check(pageTooLargeCaught, "oversized single snapshot page fails with .pageTooLarge")

        // Validation failures preserve last intact canvas, items, sequence, and requiresSnapshot
        func assertSnapshotRejected(_ badPages: [SpaceSnapshotPage], _ label: String) {
            let prevSpace = replica.space
            let prevCanvas = replica.canvas
            let prevItems = replica.itemsById
            let prevSeq = replica.lastSequence
            let prevReq = replica.requiresSnapshot
            var rejected = false
            do {
                try replica.applySnapshotPages(badPages)
            } catch {
                rejected = true
            }
            check(
                rejected
                    && replica.space == prevSpace
                    && replica.canvas == prevCanvas
                    && replica.itemsById == prevItems
                    && replica.lastSequence == prevSeq
                    && replica.requiresSnapshot == prevReq,
                label
            )
        }

        assertSnapshotRejected([], "rejects empty snapshot")
        assertSnapshotRejected(Array(pages.prefix(3)), "rejects missing page")
        assertSnapshotRejected([pages[0], pages[0], pages[2], pages[3]], "rejects duplicate page index")

        let outOfRange = SpaceSnapshotPage(
            protocolVersion: 1, space: pages[0].space, members: pages[0].members,
            pageIndex: 4, totalPages: 4, snapshotSequence: 12, canvas: pages[0].canvas, items: []
        )
        assertSnapshotRejected([outOfRange, pages[1], pages[2], pages[3]], "rejects out-of-range page index")

        let dupZonePage = SpaceSnapshotPage(
            protocolVersion: 1, space: pages[1].space, members: pages[1].members,
            pageIndex: 1, totalPages: 4, snapshotSequence: 12, canvas: pages[0].canvas, items: []
        )
        assertSnapshotRejected([pages[0], dupZonePage, pages[2], pages[3]], "rejects duplicate zone across pages")

        let dupItemPage = SpaceSnapshotPage(
            protocolVersion: 1, space: pages[3].space, members: pages[3].members,
            pageIndex: 3, totalPages: 4, snapshotSequence: 12, canvas: nil, items: pages[2].items
        )
        assertSnapshotRejected([pages[0], pages[1], pages[2], dupItemPage], "rejects duplicate item across pages")

        var otherSpace = pages[0].space
        otherSpace = SharedSpace(
            spaceId: "sp-other", title: otherSpace.title, organizerDeviceId: otherSpace.organizerDeviceId,
            mode: otherSpace.mode, preferredView: otherSpace.preferredView, state: otherSpace.state,
            createdAtMs: otherSpace.createdAtMs, expiresAtMs: otherSpace.expiresAtMs,
            catalogRevision: otherSpace.catalogRevision, accessGeneration: otherSpace.accessGeneration,
            lastSyncedAtMs: otherSpace.lastSyncedAtMs
        )
        let mixedSpacePage = SpaceSnapshotPage(
            protocolVersion: 1, space: otherSpace, members: pages[1].members,
            pageIndex: 1, totalPages: 4, snapshotSequence: 12, canvas: pages[1].canvas, items: []
        )
        assertSnapshotRejected([pages[0], mixedSpacePage, pages[2], pages[3]], "rejects mixed space_id across pages")

        let mixedSeqPage = SpaceSnapshotPage(
            protocolVersion: 1, space: pages[1].space, members: pages[1].members,
            pageIndex: 1, totalPages: 4, snapshotSequence: 13, canvas: pages[1].canvas, items: []
        )
        assertSnapshotRejected([pages[0], mixedSeqPage, pages[2], pages[3]], "rejects mixed snapshot_sequence across pages")

        var lowerRevSpace = pages[0].space
        lowerRevSpace.catalogRevision = 19
        let rollbackRevPages = pages.map {
            SpaceSnapshotPage(
                protocolVersion: $0.protocolVersion, space: lowerRevSpace, members: $0.members,
                pageIndex: $0.pageIndex, totalPages: $0.totalPages, snapshotSequence: $0.snapshotSequence,
                canvas: $0.canvas, items: $0.items
            )
        }
        assertSnapshotRejected(rollbackRevPages, "rejects catalog_revision rollback")

        let rollbackSeqPages = pages.map {
            SpaceSnapshotPage(
                protocolVersion: $0.protocolVersion, space: $0.space, members: $0.members,
                pageIndex: $0.pageIndex, totalPages: $0.totalPages, snapshotSequence: 11,
                canvas: $0.canvas, items: $0.items
            )
        }
        assertSnapshotRejected(rollbackSeqPages, "rejects snapshot_sequence rollback")

        let danglingPages = [
            pages[0],
            SpaceSnapshotPage(protocolVersion: 1, space: pages[1].space, members: pages[1].members, pageIndex: 1, totalPages: 4, snapshotSequence: 12, canvas: nil, items: []),
            pages[2],
            pages[3],
        ]
        assertSnapshotRejected(danglingPages, "rejects snapshot with dangling zone reference")

        var invalidGeomItem = pages[2].items[0]
        invalidGeomItem.boardPosition = SpaceBoardPosition(x: .nan, y: 0, width: 100, height: 100, zIndex: 1)
        let badGeomPages = [
            pages[0],
            pages[1],
            SpaceSnapshotPage(protocolVersion: 1, space: pages[2].space, members: pages[2].members, pageIndex: 2, totalPages: 4, snapshotSequence: 12, canvas: nil, items: [invalidGeomItem]),
            pages[3],
        ]
        assertSnapshotRejected(badGeomPages, "rejects snapshot with invalid NaN item geometry")

        // Spoofed atSequence argument is rejected by legacy wrapper
        let spoofReplica = SharedSpaceClientReplica(limits: smallLimits)
        spoofReplica.replaceWithSnapshotPages(pages, atSequence: 999)
        check(spoofReplica.space == nil && spoofReplica.lastSequence == 0, "legacy replaceWithSnapshotPages rejects spoofed atSequence")

        // Recovery at the SAME catalog_revision and snapshot_sequence succeeds
        try replica.applySnapshotPages(pages)
        check(replica.isSynchronized && replica.lastSequence == 12, "replica recovers cleanly at same revision and sequence")

        // Legacy snapshot without canvas & without snapshot_sequence (golden fixture)
        let fixtureURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures/stage7/space-fixtures.json")
        struct GoldenSnapOnly: Decodable {
            let snapshotPage: SpaceSnapshotPage
            enum CodingKeys: String, CodingKey { case snapshotPage = "snapshot_page" }
        }
        let golden = try JSONDecoder().decode(GoldenSnapOnly.self, from: Data(contentsOf: fixtureURL))
        let legacyReplica = SharedSpaceClientReplica()
        try legacyReplica.applySnapshotPages([golden.snapshotPage])
        check(
            legacyReplica.canvas == nil
                && legacyReplica.lastSequence == 0
                && legacyReplica.space?.catalogRevision == 7
                && legacyReplica.isSynchronized,
            "legacy snapshot without canvas/sequence loads with lastSequence 0 (not catalogRevision 7)"
        )

        var badLegacyItem = golden.snapshotPage.items[0]
        badLegacyItem.zoneId = "missing-zone"
        let badLegacyPage = SpaceSnapshotPage(
            protocolVersion: 1, space: golden.snapshotPage.space, members: golden.snapshotPage.members,
            pageIndex: 0, totalPages: 1, snapshotSequence: nil, canvas: nil, items: [badLegacyItem]
        )
        var badLegacyRejected = false
        do {
            try SharedSpaceClientReplica().applySnapshotPages([badLegacyPage])
        } catch SharedSpaceReplicaError.invalidCanvas {
            badLegacyRejected = true
        }
        check(badLegacyRejected, "legacy snapshot with zoned item but nil canvas is rejected")
    }

    private static func verifyCanvasZonesReplicaParity(check: (Bool, String) -> Void) throws {
        struct ReplicaFixture: Decodable {
            struct InitZone: Decodable {
                let zoneId: String
                let title: String
                let authorRole: String
                let revision: UInt64
                let boardPosition: SpaceBoardPosition
                enum CodingKeys: String, CodingKey {
                    case zoneId = "zone_id", title, authorRole = "author_role", revision, boardPosition = "board_position"
                }
            }
            struct InitFile: Decodable {
                let displayName: String
                let relativePath: String
                let sizeBytes: UInt64
                let mimeType: String
                let contentVersion: String
                let sha256Hex: String?
                let availability: SpaceFileAvailability
                enum CodingKeys: String, CodingKey {
                    case displayName = "display_name", relativePath = "relative_path"
                    case sizeBytes = "size_bytes", mimeType = "mime_type"
                    case contentVersion = "content_version", sha256Hex = "sha256_hex", availability
                }
            }
            struct InitItem: Decodable {
                let itemId: String
                let kind: SpaceItemKind
                let authorRole: String
                let parentFolderId: String?
                let zoneId: String?
                let title: String
                let noteText: String?
                let revision: UInt64
                let createdAtMs: Int64
                let updatedAtMs: Int64
                let deleted: Bool
                let boardPosition: SpaceBoardPosition
                let file: InitFile?
                enum CodingKeys: String, CodingKey {
                    case itemId = "item_id", kind, authorRole = "author_role"
                    case parentFolderId = "parent_folder_id", zoneId = "zone_id"
                    case title, noteText = "note_text", revision
                    case createdAtMs = "created_at_ms", updatedAtMs = "updated_at_ms"
                    case deleted, boardPosition = "board_position", file
                }
            }
            struct Step: Decodable {
                let name: String
                let actorRole: String
                let action: SpaceOperationAction
                let targetItemId: String?
                let baseItemRevision: UInt64
                let createdAtMs: Int64
                let payloadJson: String
                enum CodingKeys: String, CodingKey {
                    case name, actorRole = "actor_role", action
                    case targetItemId = "target_item_id", baseItemRevision = "base_item_revision"
                    case createdAtMs = "created_at_ms", payloadJson = "payload_json"
                }
            }
            struct StrictRejectCase: Decodable {
                let name: String
                let action: SpaceOperationAction
                let targetItemId: String?
                let baseItemRevision: UInt64
                let payloadJson: String
                enum CodingKeys: String, CodingKey {
                    case name, action, targetItemId = "target_item_id"
                    case baseItemRevision = "base_item_revision", payloadJson = "payload_json"
                }
            }
            struct SemanticCase: Decodable {
                let name: String
                let action: SpaceOperationAction
                let omittedPayloadJson: String
                let nullPayloadJson: String
                enum CodingKeys: String, CodingKey {
                    case name, action
                    case omittedPayloadJson = "omitted_payload_json"
                    case nullPayloadJson = "null_payload_json"
                }
            }
            let schemaVersion: Int
            let initialZones: [InitZone]
            let initialItems: [InitItem]
            let steps: [Step]
            let strictRejectCases: [StrictRejectCase]
            let semanticVsByteCases: [SemanticCase]
            let legacyDocumentExtraFieldJson: String
            enum CodingKeys: String, CodingKey {
                case schemaVersion = "schema_version"
                case initialZones = "initial_zones", initialItems = "initial_items"
                case steps, strictRejectCases = "strict_reject_cases"
                case semanticVsByteCases = "semantic_vs_byte_cases"
                case legacyDocumentExtraFieldJson = "legacy_document_extra_field_json"
            }
        }

        let fixtureURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures/stage7/canvas-zones-replica.json")
        let fx = try JSONDecoder().decode(ReplicaFixture.self, from: Data(contentsOf: fixtureURL))
        check(fx.schemaVersion == 1 && fx.steps.count == 14, "canvas-zones-replica.json loaded (14 steps)")

        // Stored legacy document with extra key in board_position must still decode!
        let legacyDoc = try JSONDecoder().decode(SharedSpaceDocument.self, from: Data(fx.legacyDocumentExtraFieldJson.utf8))
        check(legacyDoc.space.spaceId == "sp-legacy-extra" && legacyDoc.items.count == 1,
              "legacy stored document with extra nested field still decodes")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VerifyStage7ZonesReplicaParity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SharedSpaceStore(directoryURL: dir)
        let access = SharedSpaceAccessController(store: store)
        let sync = SharedSpaceSyncEngine(store: store, access: access)
        let org = SharedSpaceDeviceIdentity()
        let member = SharedSpaceDeviceIdentity()
        let created = try access.createSpace(title: "Replica Parity", mode: .folder, organizerIdentity: org, organizerDisplayName: "Org", nowMs: 1_000)
        let spaceId = created.document.space.spaceId
        try access.submitJoinRequest(spaceId: spaceId, inviteId: created.inviteLink.inviteId, providedSecretHashHex: created.inviteLink.inviteSecretHashHex, deviceId: member.deviceId, publicKeyB64: member.publicKeyB64, displayName: "Mem", isTemporaryGuest: false, nowMs: 1_010)
        try access.admitPendingMember(spaceId: spaceId, actorDeviceId: org.deviceId, targetDeviceId: member.deviceId, assignedRole: .member, nowMs: 1_020)

        func roleId(_ role: String) -> SharedSpaceDeviceIdentity {
            role == "organizer" ? org : member
        }

        var seedDoc = try store.loadSpaceDocument(spaceId: spaceId)!
        seedDoc.canvas = SpaceCanvasLayout(
            schemaVersion: 1,
            zones: fx.initialZones.map {
                SpaceCanvasZone(zoneId: $0.zoneId, title: $0.title, authorDeviceId: roleId($0.authorRole).deviceId, revision: $0.revision, boardPosition: $0.boardPosition)
            }
        )
        seedDoc.items = fx.initialItems.map { fi in
            let author = roleId(fi.authorRole).deviceId
            let fileMeta = fi.file.map {
                SpaceFileMetadata(
                    sourceDeviceId: author, displayName: $0.displayName, relativePath: $0.relativePath,
                    sizeBytes: $0.sizeBytes, mimeType: $0.mimeType, contentVersion: $0.contentVersion,
                    sha256Hex: $0.sha256Hex, availability: $0.availability,
                    thumbnailRef: nil, thumbnailWidth: nil, thumbnailHeight: nil, thumbnailBytes: nil
                )
            }
            return SpaceItem(
                itemId: fi.itemId, spaceId: spaceId, kind: fi.kind, authorDeviceId: author,
                parentFolderId: fi.parentFolderId, title: fi.title, noteText: fi.noteText, linkURL: nil,
                file: fileMeta, boardPosition: fi.boardPosition, zoneId: fi.zoneId,
                revision: fi.revision, createdAtMs: fi.createdAtMs, updatedAtMs: fi.updatedAtMs, deleted: fi.deleted
            )
        }
        try store.saveSpaceDocument(seedDoc)

        let initPages = try sync.buildAllSnapshotPages(spaceId: spaceId, requesterDeviceId: member.deviceId, nowMs: 1_500)
        let deltaReplica = SharedSpaceClientReplica()
        try deltaReplica.applySnapshotPages(initPages)

        var lastAppliedOp: SpaceOperation?
        for (idx, step) in fx.steps.enumerated() {
            let actor = roleId(step.actorRole)
            let gen = try store.loadSpaceDocument(spaceId: spaceId)!.space.accessGeneration
            let op = try actor.signOperation(
                SpaceOperation(
                    opId: "op-parity-\(idx)",
                    spaceId: spaceId,
                    sequence: nil,
                    authorDeviceId: actor.deviceId,
                    baseItemRevision: step.baseItemRevision,
                    action: step.action,
                    targetItemId: step.targetItemId,
                    accessGeneration: gen,
                    createdAtMs: step.createdAtMs,
                    payloadJson: step.payloadJson,
                    signatureB64: ""
                )
            )
            let hostOutcome = try sync.applyAuthenticatedZoneOperation(
                spaceId: spaceId,
                actorDeviceId: actor.deviceId,
                actorPublicKeyB64: actor.publicKeyB64,
                operation: op,
                nowMs: step.createdAtMs
            )
            guard case .applied(let seq, _) = hostOutcome else {
                check(false, "host step '\(step.name)' applied")
                return
            }
            var sequenced = op
            sequenced.sequence = seq
            let deltaOutcome = deltaReplica.applyDeltaOperation(sequenced)
            lastAppliedOp = sequenced

            let snapPages = try sync.buildAllSnapshotPages(spaceId: spaceId, requesterDeviceId: member.deviceId, nowMs: step.createdAtMs)
            let snapReplica = SharedSpaceClientReplica()
            try snapReplica.applySnapshotPages(snapPages)

            let worldMatches = snapReplica.itemsById.values.allSatisfy { snapItem in
                guard let deltaItem = deltaReplica.itemsById[snapItem.itemId] else { return false }
                return deltaReplica.worldPosition(for: deltaItem) == snapReplica.worldPosition(for: snapItem)
            }
            check(
                deltaOutcome == .applied
                    && deltaReplica.isSynchronized
                    && deltaReplica.space?.catalogRevision == snapReplica.space?.catalogRevision
                    && deltaReplica.space?.accessGeneration == snapReplica.space?.accessGeneration
                    && deltaReplica.lastSequence == snapReplica.lastSequence
                    && deltaReplica.canvas == snapReplica.canvas
                    && deltaReplica.itemsById == snapReplica.itemsById
                    && deltaReplica.deletedItemIds == snapReplica.deletedItemIds
                    && worldMatches,
                "replica parity step '\(step.name)' matches snapshot"
            )
        }

        // Verify empty zone survived and deleted tombstone stayed untouched
        let deletedItem = deltaReplica.itemsById["card-deleted"]!
        check(
            deltaReplica.canvasZone("zone-empty") != nil
                && deltaReplica.canvasZone("zone-a") == nil
                && deltaReplica.canvasZone("zone-b")?.title == "Zone B Renamed"
                && deletedItem.deleted
                && deletedItem.zoneId == nil
                && deletedItem.revision == 3
                && deletedItem.updatedAtMs == 900,
            "final parity state preserves empty zone, zone-b, and deleted card revision/timestamp"
        )

        // Duplicate replay & tampered op_id reuse
        if let replayOp = lastAppliedOp {
            let prevRev = deltaReplica.space!.catalogRevision
            let prevSeq = deltaReplica.lastSequence
            check(
                deltaReplica.applyDeltaOperation(replayOp) == .duplicate
                    && deltaReplica.space!.catalogRevision == prevRev
                    && deltaReplica.lastSequence == prevSeq,
                "duplicate zone delta replay is idempotent"
            )
            let tampered = SpaceOperation(
                opId: replayOp.opId,
                spaceId: replayOp.spaceId,
                sequence: replayOp.sequence,
                authorDeviceId: replayOp.authorDeviceId,
                baseItemRevision: replayOp.baseItemRevision,
                action: replayOp.action,
                targetItemId: replayOp.targetItemId,
                accessGeneration: replayOp.accessGeneration,
                createdAtMs: replayOp.createdAtMs,
                payloadJson: #"{"zone_id":"zone-b","base_zone_revision":99}"#,
                signatureB64: replayOp.signatureB64
            )
            let outcome = deltaReplica.applyDeltaOperation(tampered)
            let snapReq: Bool = { if case .snapshotRequired = outcome { return true }; return false }()
            check(
                snapReq && deltaReplica.requiresSnapshot && deltaReplica.space!.catalogRevision == prevRev && deltaReplica.lastSequence == prevSeq,
                "reused op_id with different content triggers requiresSnapshot without mutation"
            )
        }

        // Recover via fresh snapshot before strict reject checks
        let freshPages = try sync.buildAllSnapshotPages(spaceId: spaceId, requesterDeviceId: member.deviceId, nowMs: 2_100)
        try deltaReplica.applySnapshotPages(freshPages)
        check(deltaReplica.isSynchronized, "replica recovered before strict reject checks")

        // All strict_reject_cases rejected identically on BOTH host and replica
        let baseDoc = try store.loadSpaceDocument(spaceId: spaceId)!
        for (idx, rc) in fx.strictRejectCases.enumerated() {
            let op = try org.signOperation(
                SpaceOperation(
                    opId: "op-strict-\(idx)", spaceId: spaceId, sequence: nil,
                    authorDeviceId: org.deviceId, baseItemRevision: rc.baseItemRevision,
                    action: rc.action, targetItemId: rc.targetItemId,
                    accessGeneration: baseDoc.space.accessGeneration, createdAtMs: 2_200 + Int64(idx),
                    payloadJson: rc.payloadJson, signatureB64: ""
                )
            )
            var hostRejected = false
            do {
                _ = try sync.applyAuthenticatedZoneOperation(spaceId: spaceId, actorDeviceId: org.deviceId, actorPublicKeyB64: org.publicKeyB64, operation: op, nowMs: 2_200 + Int64(idx))
            } catch SharedSpaceSyncError.invalidOperationPayload {
                hostRejected = true
            }

            let rep = SharedSpaceClientReplica()
            try rep.applySnapshotPages(freshPages)
            let prevCanvas = rep.canvas
            let prevItems = rep.itemsById
            let prevSeq = rep.lastSequence
            var seqOp = op
            seqOp.sequence = prevSeq + 1
            let repOutcome = rep.applyDeltaOperation(seqOp)
            let repRejected: Bool = { if case .snapshotRequired = repOutcome { return true }; return false }()
            check(
                hostRejected && repRejected && rep.requiresSnapshot
                    && rep.canvas == prevCanvas && rep.itemsById == prevItems && rep.lastSequence == prevSeq,
                "strict reject '\(rc.name)' matches on host and replica without mutation"
            )
        }
        check(try store.loadSpaceDocument(spaceId: spaceId)! == baseDoc, "strict reject cases leave host document untouched")

        // Semantic equality vs raw byte inequality (no re-encoding of signed payload_json)
        let decoder = JSONDecoder()
        for sc in fx.semanticVsByteCases {
            let omittedOp = try org.signOperation(SpaceOperation(opId: "op-sem-a", spaceId: spaceId, sequence: nil, authorDeviceId: org.deviceId, baseItemRevision: 1, action: sc.action, targetItemId: "card-free", accessGeneration: 1, createdAtMs: 2_300, payloadJson: sc.omittedPayloadJson, signatureB64: ""))
            let nullOp = try org.signOperation(SpaceOperation(opId: "op-sem-a", spaceId: spaceId, sequence: nil, authorDeviceId: org.deviceId, baseItemRevision: 1, action: sc.action, targetItemId: "card-free", accessGeneration: 1, createdAtMs: 2_300, payloadJson: sc.nullPayloadJson, signatureB64: ""))
            let bytesDiffer = try SharedSpaceCrypto.canonicalOperationBytes(omittedOp) != SharedSpaceCrypto.canonicalOperationBytes(nullOp)
            let semEqual: Bool
            switch sc.action {
            case .putItemInZone:
                semEqual = try decoder.decode(SharedSpacePutItemInZonePayload.self, from: Data(sc.omittedPayloadJson.utf8))
                    == decoder.decode(SharedSpacePutItemInZonePayload.self, from: Data(sc.nullPayloadJson.utf8))
            case .moveCanvasItem:
                semEqual = try decoder.decode(SharedSpaceMoveCanvasItemPayload.self, from: Data(sc.omittedPayloadJson.utf8))
                    == decoder.decode(SharedSpaceMoveCanvasItemPayload.self, from: Data(sc.nullPayloadJson.utf8))
            default:
                semEqual = false
            }
            check(semEqual && bytesDiffer && omittedOp.payloadJson == sc.omittedPayloadJson && nullOp.payloadJson == sc.nullPayloadJson,
                  "semantic vs byte check '\(sc.name)' preserves verbatim payload_json")
        }

        // Sequence gap, missing sequence, corrupt legacy payload, and delete anti-resurrection
        let gapRep = SharedSpaceClientReplica()
        try gapRep.applySnapshotPages(freshPages)
        let gapSeq = gapRep.lastSequence + 2
        var gapOp = try org.signOperation(SpaceOperation(opId: "op-gap", spaceId: spaceId, sequence: gapSeq, authorDeviceId: org.deviceId, baseItemRevision: 0, action: .createZone, targetItemId: nil, accessGeneration: baseDoc.space.accessGeneration, createdAtMs: 2_400, payloadJson: #"{"zone_id":"z-gap","title":"Gap","board_position":{"x":0,"y":0,"width":10,"height":10,"z_index":1}}"#, signatureB64: ""))
        gapOp.sequence = gapSeq
        let gapOutcome = gapRep.applyDeltaOperation(gapOp)
        check({ if case .snapshotRequired = gapOutcome { return true }; return false }() && gapRep.requiresSnapshot && gapRep.lastSequence == freshPages[0].snapshotSequence,
              "sequence gap triggers requiresSnapshot without advancing sequence")

        let noSeqRep = SharedSpaceClientReplica()
        try noSeqRep.applySnapshotPages(freshPages)
        let resurrectItem = SpaceItem(itemId: "card-deleted", spaceId: spaceId, kind: .note, authorDeviceId: org.deviceId, parentFolderId: nil, title: "Zombie", noteText: "No", linkURL: nil, file: nil, boardPosition: .grid(at: 0), zoneId: nil, revision: 1, createdAtMs: 2_410, updatedAtMs: 2_410, deleted: false)
        let noSeqOp = try org.signOperation(SpaceOperation(opId: "op-noseq", spaceId: spaceId, sequence: nil, authorDeviceId: org.deviceId, baseItemRevision: 0, action: .createItem, targetItemId: "card-deleted", accessGeneration: baseDoc.space.accessGeneration, createdAtMs: 2_410, payloadJson: String(decoding: try JSONEncoder().encode(SharedSpaceCreateItemPayload(item: resurrectItem)), as: UTF8.self), signatureB64: ""))
        let noSeqOutcome = noSeqRep.applyDeltaOperation(noSeqOp)
        check({ if case .snapshotRequired = noSeqOutcome { return true }; return false }() && noSeqRep.itemsById["card-deleted"]?.deleted == true && noSeqRep.requiresSnapshot,
              "missing sequence triggers requiresSnapshot and never resurrects deleted item")

        let corruptRep = SharedSpaceClientReplica()
        try corruptRep.applySnapshotPages(freshPages)
        let prevCorruptSeq = corruptRep.lastSequence
        var corruptOp = try org.signOperation(SpaceOperation(opId: "op-corrupt-note", spaceId: spaceId, sequence: prevCorruptSeq + 1, authorDeviceId: org.deviceId, baseItemRevision: 1, action: .updateNote, targetItemId: "card-free", accessGeneration: baseDoc.space.accessGeneration, createdAtMs: 2_420, payloadJson: "{broken", signatureB64: ""))
        corruptOp.sequence = prevCorruptSeq + 1
        let corruptOutcome = corruptRep.applyDeltaOperation(corruptOp)
        check({ if case .snapshotRequired = corruptOutcome { return true }; return false }() && corruptRep.lastSequence == prevCorruptSeq && corruptRep.requiresSnapshot,
              "corrupt legacy update_note payload triggers requiresSnapshot without advancing sequence")
    }

    private static func verifyCatalogReader(check: (Bool, String) -> Void) throws {
        typealias Reader = SharedSpaceGuestSession.CatalogReader
        func page(_ ids: [String], offset: Int = 0, next: Int? = nil,
                  revision: String = "5", title: String = "Studio") throws -> Data {
            let rows = ids.map { ["item_id": $0, "author_device_id": "owner", "title": "Note",
                                  "kind": "note", "note_text": "Привет"] }
            var frame: [String: Any] = ["type": "SPACE_CATALOG_SNAPSHOT", "revision": revision,
                                        "space": ["preferred_view": "board", "title": title],
                                        "offset": offset, "items": rows]
            frame["next"] = next
            return try JSONSerialization.data(withJSONObject: frame)
        }
        func rejects(_ initial: Reader, _ data: Data, _ label: String) throws {
            var reader = initial
            do {
                _ = try reader.append(data)
                check(false, "catalog rejects " + label)
            } catch SharedSpaceGuestSession.Failure.invalidMessage {
                check(true, "catalog rejects " + label)
            }
        }

        let empty = Reader()
        try rejects(empty, page(["a", "a"]), "duplicate IDs in one page")
        try rejects(empty, page(["a"], offset: -1), "negative offset")
        try rejects(empty, page(["a"], offset: 1), "nonzero first offset")
        try rejects(empty, page(["a"], next: 0), "non-advancing cursor")
        try rejects(empty, page(["a", "b"], next: 1), "overlapping cursor")
        try rejects(empty, page(["a"], next: SharedSpaceLimits.current.maxItemsPerSpace), "cursor beyond item cap")
        try rejects(empty, page([], next: 1), "empty nonterminal page")
        try rejects(empty, page(["a"], revision: "05"), "noncanonical revision")
        try rejects(empty, page((0...SharedSpaceLimits.current.snapshotPageSize).map(String.init)), "oversized page")

        // Tombstones count toward offsets but are not transmitted as visible rows.
        var partial = empty
        guard case .request(let data) = try partial.append(page(["a"], next: 3)),
              let request = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            check(false, "catalog requests next page")
            return
        }
        check(request["type"] as? String == "SPACE_SYNC_REQUEST" && request["offset"] as? Int == 3
              && request["revision"] as? String == "5", "catalog follows server cursor across deleted rows")
        try rejects(partial, page(["a"], offset: 3), "duplicate IDs across pages")
        try rejects(partial, page(["b"], offset: 1), "visible count instead of requested cursor")
        try rejects(partial, page(["b"], offset: 4), "skipped page")
        try rejects(partial, page(["b"], offset: 3, title: "Changed"), "title mismatch within revision")
        try rejects(partial, page(["b"], offset: 3, revision: "6"), "revision change without restart")
        try rejects(partial, page(["b"], revision: "4"), "revision rollback")

        var stable = partial
        guard case .complete(let snapshot) = try stable.append(page(["b"], offset: 3)) else {
            check(false, "catalog completes valid pages")
            return
        }
        check(snapshot.items.map(\.itemId) == ["a", "b"] && snapshot.pageCount == 2,
              "catalog returns a single ordered snapshot")
        try rejects(stable, page(["c"], revision: "6"), "page after completion")

        var restarted = partial
        guard case .complete(let fresh) = try restarted.append(page(["c"], revision: "6", title: "New")) else {
            check(false, "catalog completes newer revision")
            return
        }
        check(fresh.items.map(\.itemId) == ["c"] && fresh.revision == 6 && fresh.pageCount == 1
              && fresh.title == "New", "catalog restart discards old rows and metadata")
        for revision in 6...8 {
            _ = try partial.append(page(["a"], next: 1, revision: String(revision)))
        }
        try rejects(partial, page(["a"], revision: "9"), "unbounded revision restarts")

        // The public v2 fixture is shared with the Windows and browser readers.
        typealias Object = [String: Any]
        let fixtureURL = URL(fileURLWithPath: "fixtures/stage7/catalog-zones-v2.json")
        let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! Object
        let frames = fixture["pages"] as! [Object]
        func encode(_ object: Object) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        let room = "space-network"
        var v2 = Reader(expectedSpaceId: room)
        let first = try encode(frames[0])
        try rejects(Reader(expectedSpaceId: "other"), first, "page for another space")
        guard case .request(let nextData) = try v2.append(first),
              let continuation = try JSONSerialization.jsonObject(with: nextData) as? Object else {
            check(false, "zones-only page must continue")
            return
        }
        check(continuation["catalog_version"] as? Int == 2 && continuation["access_generation"] as? String == "7"
              && continuation["offset"] as? Int == 1 && continuation["revision"] as? String == "9007199254740993",
              "v2 continuation preserves exact revision and generation")
        try rejects(v2, encode(frames[2]), "lost zone page")
        var rotated = v2
        var rotation = frames[0]
        rotation["access_generation"] = "8"
        rotation["zones"] = frames[1]["zones"]
        rotation.removeValue(forKey: "next")
        guard case .complete(let freshBoard) = try rotated.append(encode(rotation)) else {
            check(false, "generation restart must complete")
            return
        }
        check(freshBoard.accessGeneration == 8 && freshBoard.zones.map(\.zoneId) == ["zone-empty"],
              "new generation at same revision discards all old pages")
        try rejects(v2, page(["a"], offset: 1, revision: "9007199254740993"), "legacy downgrade mid-snapshot")
        for (key, value) in [("revision", "9007199254740994"), ("access_generation", "8"),
                             ("revision", "18446744073709551616"), ("space_id", "other")] {
            var mixed = frames[1]
            mixed[key] = value
            try rejects(v2, encode(mixed), "mixed or invalid \(key) in v2")
        }
        var duplicate = frames[1]
        duplicate["zones"] = frames[0]["zones"]
        try rejects(v2, encode(duplicate), "duplicate zone across pages")
        var invalid = frames[1]
        var invalidZones = invalid["zones"] as! [Object]
        invalidZones[0]["board_width"] = -1
        invalid["zones"] = invalidZones
        try rejects(v2, encode(invalid), "negative zone width")
        _ = try v2.append(encode(frames[1]))
        var unknown = frames[2]
        var rows = unknown["items"] as! [Object]
        rows[0]["zone_id"] = "unknown"
        unknown["items"] = rows
        try rejects(v2, encode(unknown), "item in missing zone")
        guard case .complete(let board) = try v2.append(encode(frames[2])) else {
            check(false, "incomplete v2 fixture")
            return
        }
        check(board.zones.map(\.zoneId) == ["zone-a", "zone-empty"] && board.pageCount == 3
              && board.items.first?.boardX == -80.25 && board.items.first?.boardY == 60.5,
              "v2 guest keeps empty zones and does not double-add zone offset")

        let space = SharedSpace(spaceId: room, title: "Studio", organizerDeviceId: "host-a", mode: .board,
                                preferredView: .board, state: .active, createdAtMs: 1,
                                catalogRevision: 9_007_199_254_740_993, accessGeneration: 7)
        let note = SpaceItem(itemId: "note-a", spaceId: room, kind: .note, authorDeviceId: "host-a",
                             title: "Take", noteText: "Scene 1",
                             boardPosition: .init(x: 20, y: 20, width: 220, height: 120, zIndex: 2),
                             zoneId: "zone-a", revision: 4, createdAtMs: 1, updatedAtMs: 1, deleted: false)
        let zones = board.zones.map {
            SpaceCanvasZone(zoneId: $0.zoneId, title: $0.title, authorDeviceId: "private-author", revision: 3,
                            boardPosition: .init(x: $0.boardX, y: $0.boardY, width: 580, height: 290, zIndex: 1))
        }
        var doc = SharedSpaceDocument(space: space, members: [], items: [note], opLog: [], invites: [],
                                      canvas: .init(schemaVersion: 1, zones: zones))
        for (i, expected) in frames.enumerated() {
            var withCaps = expected
            withCaps["zone_commands_version"] = 1
            withCaps["cursor_version"] = 1
            withCaps["drag_version"] = 1
            withCaps["zone_drag_version"] = 1
            withCaps["file_status_version"] = 1
            withCaps["transfer_control_version"] = 1
            withCaps["direct_link_version"] = 1
            let limit = try encode(withCaps).count
            let produced = try SharedSpaceHostSession.catalogPage(doc, offset: i, includeZones: true, maxBytes: limit)
            let object = try JSONSerialization.jsonObject(with: produced.data) as! NSDictionary
            check(object.isEqual(withCaps) && produced.data.count == limit, "v2 host matches exact public frame \(i)")
            do {
                _ = try SharedSpaceHostSession.catalogPage(doc, offset: i, includeZones: true, maxBytes: limit - 1)
                check(false, "v2 host must reject budget - 1 for frame \(i)")
            } catch SharedSpaceHostSession.Failure.invalidMessage {
                check(true, "v2 host enforces exact byte budget with file_status_version for frame \(i)")
            }
        }
        let legacy = try SharedSpaceHostSession.catalogPage(doc, offset: 0, includeZones: false, maxBytes: 65536)
        let legacyObject = try JSONSerialization.jsonObject(with: legacy.data) as! [String: Any]
        check(legacyObject["zone_commands_version"] == nil
              && legacyObject["cursor_version"] == nil
              && legacyObject["drag_version"] == nil
              && legacyObject["zone_drag_version"] == nil
              && legacyObject["file_status_version"] == nil
              && legacyObject["transfer_control_version"] == nil
              && legacyObject["direct_link_version"] == nil,
              "v1 host omits all v2 capability flags")
        for control in [SpaceTransferControl.subscribeDirect,
                        .connect(transferId: "xfer-1", grantId: "g-1", peerDeviceId: "dev-2")] {
            let bytes = try control.encode()
            check((try? SpaceTransferControl.decode(bytes)) == control, "direct transfer control round-trip")
            var fields = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
            fields["local_path"] = "/private"
            check((try? SpaceTransferControl.decode(encode(fields))) == nil, "direct control rejects extra fields")
        }
        for badPeer in ["", "/tmp/file", String(repeating: "x", count: 129)] {
            let control = SpaceTransferControl.connect(transferId: "xfer-1", grantId: "g-1", peerDeviceId: badPeer)
            check((try? control.encode()) == nil, "direct control rejects invalid peer IDs")
        }
        var legacyReader = Reader(expectedSpaceId: room)
        guard case .complete(let flat) = try legacyReader.append(legacy.data) else {
            check(false, "incomplete legacy snapshot")
            return
        }
        check(flat.zones.isEmpty && flat.accessGeneration == nil && flat.items.first?.boardX == -80.25,
              "legacy guest gets a flat catalog in world coordinates")
        do {
            _ = try SharedSpaceHostSession.catalogPage(doc, offset: 0, includeZones: true, maxBytes: first.count - 1)
            check(false, "oversized zone should fail")
        } catch SharedSpaceHostSession.Failure.invalidMessage { check(true, "oversized zone fails without stalled cursor") }
        doc.items = []
        let zonesOnly = try SharedSpaceHostSession.catalogPage(doc, offset: 0, includeZones: true, maxBytes: 65536)
        var zoneReader = Reader(expectedSpaceId: room)
        guard case .complete(let zoneBoard) = try zoneReader.append(zonesOnly.data) else {
            check(false, "incomplete zones-only board")
            return
        }
        check(zoneBoard.zones.count == 2 && zoneBoard.items.isEmpty, "zones without any items survive")
    }

    private static func verifyGuestMoves(directory: URL, initial: SharedSpaceDocument,
                                         member: SharedSpaceDeviceIdentity, viewer: SharedSpaceDeviceIdentity,
                                         now: Int64, check: (Bool, String) -> Void) throws {
        let store = try SharedSpaceStore(directoryURL: directory)
        let access = SharedSpaceAccessController(store: store)
        var doc = initial
        let id = doc.space.spaceId
        let original = SpaceItem(itemId: "shared-note", spaceId: id, kind: .note,
                                 authorDeviceId: doc.space.organizerDeviceId, parentFolderId: nil, title: "Shot",
                                 noteText: "Keep", boardPosition: .grid(at: 0), revision: 1,
                                 createdAtMs: now, updatedAtMs: now, deleted: false)
        doc.items = [original]
        try store.saveSpaceDocument(doc)
        let before = original.boardPosition!
        func move(_ author: SharedSpaceDeviceIdentity, id opId: String, parent: String? = nil,
                  x: Double = -77, width: Double? = nil, z: Int? = nil, generation: UInt64? = nil,
                  raw: String? = nil) throws -> SpaceOperation {
            let position = SpaceBoardPosition(x: x, y: 185, width: width ?? before.width, height: before.height,
                                              zIndex: z ?? before.zIndex)
            let payload = SharedSpaceMoveItemPayload(parentFolderId: parent, boardPosition: position)
            let encoded = try JSONEncoder().encode(payload)
            return try author.signOperation(SpaceOperation(opId: opId, spaceId: id, authorDeviceId: author.deviceId,
                baseItemRevision: 1, action: .moveItem, targetItemId: original.itemId,
                accessGeneration: generation ?? initial.space.accessGeneration, createdAtMs: now + 1,
                payloadJson: raw ?? String(decoding: encoded, as: UTF8.self), signatureB64: ""))
        }
        func apply(_ op: SpaceOperation, channel: String? = nil) throws -> String {
            try access.applyGuestMove(spaceId: id, deviceId: channel ?? op.authorDeviceId, operation: op, nowMs: now + 2)
        }

        let signed = try move(member, id: "drag")
        check(try apply(move(viewer, id: "viewer")) == "denied", "signed viewer cannot move a card")
        check(try apply(signed, channel: viewer.deviceId) == "denied", "move author must match channel")
        check(try apply(move(member, id: "parent", parent: "other")) == "denied", "move cannot reparent")
        check(try apply(move(member, id: "resize", width: before.width + 1)) == "denied", "move cannot resize")
        check(try apply(move(member, id: "stack", z: before.zIndex + 1)) == "denied", "move cannot reorder")
        check(try apply(move(member, id: "generation", generation: initial.space.accessGeneration + 1)) == "denied",
              "move requires current access generation")
        let invalid = #"{"board_position":{"x":1e999,"y":0,"width":240,"height":160,"z_index":1}}"#
        check(try apply(move(member, id: "invalid", raw: invalid)) == "denied", "move rejects nonfinite position")
        check(try store.loadSpaceDocument(spaceId: id) == doc, "rejected moves leave journal and catalog unchanged")
        var zoned = doc
        zoned.canvas = SpaceCanvasLayout(schemaVersion: 1, zones: [
            SpaceCanvasZone(zoneId: "zone", title: "Cuts", authorDeviceId: doc.space.organizerDeviceId,
                            revision: 1, boardPosition: .grid(at: 0))
        ])
        zoned.items[0].zoneId = "zone"
        try store.saveSpaceDocument(zoned)
        check(try apply(signed) == "denied", "guest move rejects zone-relative positions")
        try store.saveSpaceDocument(doc)
        check(try apply(signed) == "applied", "member moves organizer card")
        check(try apply(signed) == "duplicate", "authenticated move retry is idempotent")
        var forged = signed
        forged.signatureB64 = "invalid"
        check(try apply(forged) == "denied", "duplicate still requires valid signature")
        check(try apply(move(member, id: "drag", x: 33)) == "denied", "move ID cannot identify another operation")
        check(try apply(move(member, id: "stale")) == "conflict", "stale move reports revision conflict")
        let after = try store.loadSpaceDocument(spaceId: id)!
        var expected = original
        expected.boardPosition = SpaceBoardPosition(x: -77, y: 185, width: before.width, height: before.height,
                                                    zIndex: before.zIndex)
        expected.revision = 2
        expected.updatedAtMs = now + 1
        check(after.items == [expected] && after.opLog.count == doc.opLog.count + 1 &&
              after.space.catalogRevision == doc.space.catalogRevision + 1,
              "guest move preserves content, author, size, z-index and exactly one revision")
    }

    static func main() async throws {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        try verifyCatalogReader(check: check)
        try verifyCanvasZonesGeometry(check: check)
        try verifyCanvasZonesSync(check: check)
        try verifyCanvasZonesSnapshots(check: check)
        try verifyCanvasZonesReplicaParity(check: check)

        let fixtureURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures/stage7/space-fixtures.json")
        let fixtureData = try Data(contentsOf: fixtureURL)
        let bundle = try JSONDecoder().decode(FixtureBundle.self, from: fixtureData)

        // 1. Limits & Round-Trip
        check(bundle.limits == SharedSpaceLimits.current, "fixture limits match SharedSpaceLimits.current")
        let reencoded = try JSONEncoder().encode(bundle)
        let redecoded = try JSONDecoder().decode(FixtureBundle.self, from: reencoded)
        check(redecoded.spaceBoard == bundle.spaceBoard, "JSON round-trip preserves space_board")
        check(redecoded.snapshotPage == bundle.snapshotPage, "JSON round-trip preserves snapshot_page")

        // 2. Identical display names distinguished by device_id
        let sameNameMembers = bundle.members.filter { $0.displayName == "Рабочий ПК" }
        check(sameNameMembers.count == 2 && sameNameMembers[0].deviceId != sameNameMembers[1].deviceId,
              "identical display names have distinct device_ids")

        // 3. Private local binding isolation in shared snapshot
        let snapshotBytes = try JSONEncoder().encode(bundle.snapshotPage)
        let snapshotStr = String(decoding: snapshotBytes, as: UTF8.self)
        check(!snapshotStr.contains(bundle.localBinding.localPath) && !snapshotStr.contains("volume_identifier"),
              "snapshot_page excludes private local_binding fields")

        // 4. Verify signed golden operations and transfer grant
        do {
            try SharedSpaceCrypto.verifyOperation(bundle.operations[0], authorPublicKeyB64: bundle.organizerPublicKeyB64)
            try SharedSpaceCrypto.verifyOperation(bundle.operations[1], authorPublicKeyB64: bundle.memberPublicKeyB64)
            check(true, "golden SpaceOperation signatures verify")
        } catch {
            check(false, "golden SpaceOperation signatures verify: \(error)")
        }

        do {
            let g = bundle.transferGrant
            for instant in [g.issuedAtMs - 1, g.expiresAtMs] {
                do {
                    try SharedSpaceCrypto.verifyTransferGrant(
                        bundle.transferGrant,
                        organizerPublicKeyB64: bundle.organizerPublicKeyB64,
                        expectedSpaceId: "space-board-002",
                        expectedAccessGeneration: 2,
                        expectedOwnerDeviceId: "dev-win-001",
                        expectedRequesterDeviceId: "dev-mac-002",
                        expectedItemId: "item-file-002",
                        expectedContentVersion: "v1-104857600",
                        nowMs: instant
                    )
                    check(false, "grant outside lease rejected")
                } catch SharedSpaceCryptoError.expiredGrant {
                    check(true, "grant outside lease rejected")
                }
            }
            for (now, expiry, expected) in [(Int64(10), Int64(11), Int64(11)), (.max - 1, .max, .max)] {
                let end = try SharedSpaceTransferEngine.grantDeadline(nowMs: now, spaceExpiry: expiry, limits: .current)
                check(end == expected, "grant deadline bounded by room and clock")
            }
            try SharedSpaceCrypto.verifyTransferGrant(
                bundle.transferGrant,
                organizerPublicKeyB64: bundle.organizerPublicKeyB64,
                expectedSpaceId: "space-board-002",
                expectedAccessGeneration: 2,
                expectedOwnerDeviceId: "dev-win-001",
                expectedRequesterDeviceId: "dev-mac-002",
                expectedItemId: "item-file-002",
                expectedContentVersion: "v1-104857600",
                nowMs: 1_765_700_650_000
            )
            check(true, "golden SpaceTransferGrant verifies")
        } catch {
            check(false, "golden SpaceTransferGrant verifies: \(error)")
        }

        // 5. Security failure cases for grants and operations
        do {
            try SharedSpaceCrypto.verifyTransferGrant(
                bundle.transferGrant,
                organizerPublicKeyB64: bundle.memberPublicKeyB64,
                expectedSpaceId: "space-board-002",
                expectedAccessGeneration: 2,
                expectedOwnerDeviceId: "dev-win-001",
                expectedRequesterDeviceId: "dev-mac-002",
                expectedItemId: "item-file-002",
                expectedContentVersion: "v1-104857600",
                nowMs: 1_765_700_650_000
            )
            check(false, "grant signed by non-organizer public key must fail")
        } catch SharedSpaceCryptoError.invalidSignature {
            check(true, "grant with wrong public key rejected")
        }

        do {
            try SharedSpaceCrypto.verifyTransferGrant(
                bundle.transferGrant,
                organizerPublicKeyB64: bundle.organizerPublicKeyB64,
                expectedSpaceId: "space-board-002",
                expectedAccessGeneration: 2,
                expectedOwnerDeviceId: "dev-win-001",
                expectedRequesterDeviceId: "dev-mac-002",
                expectedItemId: "item-file-002",
                expectedContentVersion: "v1-104857600",
                nowMs: bundle.transferGrant.expiresAtMs + 1
            )
            check(false, "expired grant must fail")
        } catch SharedSpaceCryptoError.expiredGrant {
            check(true, "expired grant rejected")
        }

        do {
            try SharedSpaceCrypto.verifyTransferGrant(
                bundle.transferGrant,
                organizerPublicKeyB64: bundle.organizerPublicKeyB64,
                expectedSpaceId: "space-folder-001",
                expectedAccessGeneration: 2,
                expectedOwnerDeviceId: "dev-win-001",
                expectedRequesterDeviceId: "dev-mac-002",
                expectedItemId: "item-file-002",
                expectedContentVersion: "v1-104857600",
                nowMs: 1_765_700_650_000
            )
            check(false, "grant used in wrong space must fail")
        } catch SharedSpaceCryptoError.wrongSpace {
            check(true, "wrong space grant rejected")
        }

        do {
            try SharedSpaceCrypto.verifyTransferGrant(
                bundle.transferGrant,
                organizerPublicKeyB64: bundle.organizerPublicKeyB64,
                expectedSpaceId: "space-board-002",
                expectedAccessGeneration: 3,
                expectedOwnerDeviceId: "dev-win-001",
                expectedRequesterDeviceId: "dev-mac-002",
                expectedItemId: "item-file-002",
                expectedContentVersion: "v1-104857600",
                nowMs: 1_765_700_650_000
            )
            check(false, "stale access_generation grant must fail")
        } catch SharedSpaceCryptoError.staleAccessGeneration {
            check(true, "stale access_generation rejected")
        }

        let orgKey = try P256.Signing.PrivateKey(rawRepresentation: Data((0..<32).map { UInt8(($0 &+ 11) & 0xff) }))
        let orgIdentity = SharedSpaceDeviceIdentity(deviceId: "dev-org-001", privateKey: orgKey)
        let overlongGrant = try orgIdentity.signTransferGrant(
            SpaceTransferGrant(
                grantId: "grant-overlong",
                spaceId: "space-board-002",
                accessGeneration: 2,
                organizerDeviceId: "dev-org-001",
                requesterDeviceId: "dev-mac-002",
                ownerDeviceId: "dev-win-001",
                itemId: "item-file-002",
                contentVersion: "v1-104857600",
                transferId: "xfer-overlong",
                issuedAtMs: 1_765_700_600_000,
                expiresAtMs: 1_765_700_600_000 + 121_000,
                signatureB64: ""
            )
        )
        do {
            try SharedSpaceCrypto.verifyTransferGrant(
                overlongGrant,
                organizerPublicKeyB64: bundle.organizerPublicKeyB64,
                expectedSpaceId: "space-board-002",
                expectedAccessGeneration: 2,
                expectedOwnerDeviceId: "dev-win-001",
                expectedRequesterDeviceId: "dev-mac-002",
                expectedItemId: "item-file-002",
                expectedContentVersion: "v1-104857600",
                nowMs: 1_765_700_610_000
            )
            check(false, "overlong lease > 120s must fail")
        } catch SharedSpaceCryptoError.leaseTooLong {
            check(true, "overlong lease > 120s rejected")
        }

        let replayGuard = SharedSpaceGrantReplayGuard()
        func context(_ transfer: String, _ org: String, _ expiry: Int64?) -> SpaceTransferContext {
            SpaceTransferContext(
                organizerDeviceId: org, organizerPublicKeyB64: bundle.organizerPublicKeyB64,
                spaceId: "space-board-002", accessGeneration: 2, spaceExpiry: expiry,
                ownerDeviceId: "dev-win-001", requesterDeviceId: "dev-mac-002",
                itemId: "item-file-002", contentVersion: "v1-104857600", transferId: transfer
            )
        }
        for invalid in [context("other", "dev-org-001", nil), context("xfer-001", "other", nil),
                        context("xfer-001", "dev-org-001", 1_765_700_700_000)] {
            do {
                try invalid.accept(bundle.transferGrant, nowMs: 1_765_700_650_000, replay: replayGuard)
                check(false, "mismatched transfer context")
            } catch SharedSpaceCryptoError.wrongTransferContext {
                check(true, "mismatched transfer context rejected before redemption")
            }
        }
        let validContext = context("xfer-001", "dev-org-001", nil)
        try validContext.accept(bundle.transferGrant, nowMs: 1_765_700_650_000, replay: replayGuard)
        do {
            try validContext.accept(bundle.transferGrant, nowMs: 1_765_700_650_001, replay: replayGuard)
            check(false, "duplicate grant redemption must fail")
        } catch SharedSpaceCryptoError.grantReplayDetected {
            check(true, "grant replay rejected")
        }

        // 6. Validation helpers
        check((try? SharedSpaceValidator.validateLinkURL("https://example.test/path?q=1")) != nil, "HTTPS URL accepted")
        check((try? SharedSpaceValidator.validateLinkURL("javascript:alert(1)")) == nil, "javascript URL rejected")
        check((try? SharedSpaceValidator.validateLinkURL("file:///etc/passwd")) == nil, "file URL rejected")
        check((try? SharedSpaceValidator.validateRelativePath("Съёмка/14 декабря/clip.mov")) != nil, "safe Cyrillic relative path accepted")
        check((try? SharedSpaceValidator.validateRelativePath("../escape.mov")) == nil, "parent traversal rejected")
        check((try? SharedSpaceValidator.validateRelativePath("/abs/clip.mov")) == nil, "absolute path rejected")
        check((try? SharedSpaceValidator.validateRelativePath("C:clip.mov")) == nil, "Windows drive prefix rejected")
        check((try? SharedSpaceValidator.validateNoteText(String(repeating: "a", count: 32_769))) == nil, "oversized note rejected")
        check((try? SharedSpaceValidator.validateBoardLifetime(3_599)) == nil, "sub-1h board lifetime rejected")
        check((try? SharedSpaceValidator.validateBoardLifetime(86_400)) != nil, "24h board lifetime accepted")

        // 7. In-memory KeyStore persistence
        let memStore = InMemorySharedSpaceKeyStore()
        let id1 = try SharedSpaceDeviceIdentity.loadOrCreate(using: memStore)
        let id2 = try SharedSpaceDeviceIdentity.loadOrCreate(using: memStore)
        check(id1.deviceId == id2.deviceId && id1.publicKeyB64 == id2.publicKeyB64, "identity reloads identically from KeyStore")

        // 8. Atomic Store, temp cleanup, local binding isolation, tombstones, schema check
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("VerifyStage7-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = try SharedSpaceStore(directoryURL: tempRoot)
        let doc = SharedSpaceDocument(
            space: bundle.spaceBoard,
            members: bundle.members,
            items: bundle.items,
            opLog: bundle.operations,
            invites: [
                SpaceInviteRecord(
                    inviteId: "inv-001",
                    spaceId: bundle.spaceBoard.spaceId,
                    defaultRole: .viewer,
                    createdAtMs: 1_765_700_100_000,
                    expiresAtMs: 1_765_786_500_000,
                    revoked: false
                ),
            ]
        )
        try store.saveSpaceDocument(doc)
        try store.saveLocalBindings([bundle.localBinding], spaceId: bundle.spaceBoard.spaceId)
        try store.recordTombstone(bundle.tombstone)

        // Create stale tmp artifacts simulating a crash mid-write
        let staleSpaceTmp = tempRoot.appendingPathComponent("spaces/crash.json.tmp.abc")
        let staleBindingTmp = tempRoot.appendingPathComponent("bindings/crash.json.tmp.xyz")
        FileManager.default.createFile(atPath: staleSpaceTmp.path, contents: Data("partial".utf8))
        FileManager.default.createFile(atPath: staleBindingTmp.path, contents: Data("partial".utf8))

        let reopened = try SharedSpaceStore(directoryURL: tempRoot)
        check(!FileManager.default.fileExists(atPath: staleSpaceTmp.path) && !FileManager.default.fileExists(atPath: staleBindingTmp.path),
              "stale tmp files cleaned up on reopen")

        let loadedDoc = try reopened.loadSpaceDocument(spaceId: bundle.spaceBoard.spaceId)
        let loadedBindings = try reopened.loadLocalBindings(spaceId: bundle.spaceBoard.spaceId)
        let savedDocRaw = try String(contentsOf: tempRoot.appendingPathComponent("spaces/\(bundle.spaceBoard.spaceId).json"), encoding: .utf8)
        check(loadedDoc == doc, "saved SharedSpaceDocument reloads cleanly")
        check(loadedBindings == [bundle.localBinding], "saved LocalFileBindings reload cleanly")
        check(!savedDocRaw.contains(bundle.localBinding.localPath), "space catalog file contains zero private local paths")
        check(try reopened.isClosedSpace(spaceId: bundle.closedSpace.spaceId), "tombstone persists across reopen")
        check(try reopened.schemaVersion() == 1, "schema_version is 1")

        // Canvas migration and the same zone document consumed by the Rust core.
        do {
            var legacy = doc
            legacy.space = bundle.closedSpace
            legacy.items[0].boardPosition = nil
            let migrated = try legacy.migratedToCanvas()
            check(try migrated.migratedToCanvas() == migrated, "canvas migration is idempotent")
            check(migrated.space == legacy.space && migrated.opLog == legacy.opLog &&
                  migrated.members == legacy.members && migrated.invites == legacy.invites,
                  "migration does not reopen a room or change membership and history")
            check(migrated.items[0].boardPosition == SpaceBoardPosition(x: 40, y: 40, width: 240, height: 160, zIndex: 1) &&
                  migrated.items.map(\.parentFolderId) == legacy.items.map(\.parentFolderId) &&
                  migrated.items.allSatisfy { $0.zoneId == nil }, "layout fills gaps without converting folders")
            for item in legacy.items where item.boardPosition != nil {
                check(migrated.items.contains(item), "migration preserves existing board position")
            }
            let path = fixtureURL.deletingLastPathComponent().appendingPathComponent("canvas-v1.json")
            let canvasDoc = try JSONDecoder().decode(SharedSpaceDocument.self, from: Data(contentsOf: path))
            let world = canvasDoc.worldPosition(for: canvasDoc.items[0])
            check(world?.x == -100 && world?.y == 160, "zone offset applies to local item coordinates")
            try reopened.saveSpaceDocument(canvasDoc)
            let room = canvasDoc.space.spaceId
            check(try reopened.loadSpaceDocument(spaceId: room) == canvasDoc, "zone survives save and reopen")
            func rejects(_ label: String, _ change: (inout SharedSpaceDocument) -> Void) throws {
                var candidate = canvasDoc
                change(&candidate)
                do {
                    try reopened.saveSpaceDocument(candidate)
                    check(false, label)
                } catch is SharedSpaceStoreError {
                    check(try reopened.loadSpaceDocument(spaceId: room) == canvasDoc, label)
                }
            }
            try rejects("reject unknown canvas schema without overwriting") {
                $0.canvas = SpaceCanvasLayout(schemaVersion: 2, zones: [])
            }
            try rejects("reject zone membership without canvas") { $0.canvas = nil }
            try rejects("reject dangling zone") { $0.items[0].zoneId = "missing" }
            try rejects("reject unpositioned zone member") { $0.items[0].boardPosition = nil }
            try rejects("reject blank zone title") { $0.canvas?.zones[0].title = "  " }
            try rejects("reject duplicate zone") { $0.canvas?.zones.append(canvasDoc.canvas!.zones[0]) }
            try rejects("reject invalid zone frame") {
                $0.canvas?.zones[0].boardPosition = SpaceBoardPosition(x: 0, y: 0, width: 0, height: 1, zIndex: 0)
            }
            let canvasURL = tempRoot.appendingPathComponent("spaces/\(room).json")
            var future = canvasDoc
            future.canvas = SpaceCanvasLayout(schemaVersion: 99, zones: [])
            let futureBytes = try JSONEncoder().encode(future)
            try futureBytes.write(to: canvasURL)
            do {
                _ = try reopened.loadSpaceDocument(spaceId: room)
                check(false, "reject unknown canvas on disk")
            } catch SharedSpaceStoreError.unsupportedSchemaVersion(99) {
                check(try Data(contentsOf: canvasURL) == futureBytes, "unknown canvas remains intact on disk")
            }
        }

        // Future unknown schema version rejection
        let badMeta = Data("{\"schema_version\":99,\"updated_at_ms\":1}".utf8)
        try badMeta.write(to: tempRoot.appendingPathComponent("store-meta.json"))
        do {
            _ = try SharedSpaceStore(directoryURL: tempRoot)
            check(false, "unsupported schema_version must throw")
        } catch SharedSpaceStoreError.unsupportedSchemaVersion(99) {
            check(true, "unsupported future schema_version rejected cleanly")
        }

        // 9. Stage 7.2 Invite Link Table Tests
        let inviteCasesURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures/stage7/invite-cases.json")
        let inviteCases = try JSONDecoder().decode(
            InviteCasesBundle.self,
            from: try Data(contentsOf: inviteCasesURL)
        )
        for c in inviteCases.linkCases {
            do {
                let parsed = try SharedSpaceInviteLink.parse(c.url, allowLoopback: c.allowLoopback)
                let redactedSafe = !String(describing: parsed).contains(parsed.secretString)
                check(
                    c.expectValid && parsed.spaceId == c.expectedSpaceId && parsed.inviteId == c.expectedInviteId && redactedSafe,
                    "invite link case '\(c.name)'"
                )
            } catch let err as SharedSpaceLinkError {
                check(!c.expectValid && mapLinkError(err) == c.expectedError, "invite link case '\(c.name)'")
            }
        }

        // 10. Stage 7.2 Access Control, Admission, Invite Rotation, Role Matrix & Expiry
        let accessDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VerifyStage7Access-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: accessDir) }
        let accessStore = try SharedSpaceStore(directoryURL: accessDir)
        let access = SharedSpaceAccessController(store: accessStore)

        let m1Id = SharedSpaceDeviceIdentity(deviceId: "dev-member-01")
        let m2Id = SharedSpaceDeviceIdentity(deviceId: "dev-viewer-02")
        let outsiderId = SharedSpaceDeviceIdentity(deviceId: "dev-outsider-03")
        let baseNow: Int64 = 1_765_700_000_000

        let created = try access.createSpace(
            title: "Съёмка 14 декабря",
            mode: .board,
            organizerIdentity: orgIdentity,
            organizerDisplayName: "Аня · Mac",
            lifetimeSeconds: 86_400,
            nowMs: baseNow
        )
        let spaceId = created.document.space.spaceId
        let inv1 = created.inviteLink

        // Wrong secret rejected
        do {
            _ = try access.submitJoinRequest(
                spaceId: spaceId,
                inviteId: inv1.inviteId,
                providedSecretHashHex: String(repeating: "0", count: 64),
                deviceId: outsiderId.deviceId,
                publicKeyB64: outsiderId.publicKeyB64,
                displayName: "Чужак",
                isTemporaryGuest: true,
                nowMs: baseNow + 100
            )
            check(false, "invalid invite secret must fail")
        } catch SharedSpaceAccessError.invalidInviteSecret {
            check(true, "invalid invite secret rejected")
        }

        // Join request pending -> catalog blocked before admission
        try access.submitJoinRequest(
            spaceId: spaceId,
            inviteId: inv1.inviteId,
            providedSecretHashHex: inv1.inviteSecretHashHex,
            deviceId: m1Id.deviceId,
            publicKeyB64: m1Id.publicKeyB64,
            displayName: "Борис · ПК",
            isTemporaryGuest: false,
            nowMs: baseNow + 200
        )
        try access.submitJoinRequest(
            spaceId: spaceId,
            inviteId: inv1.inviteId,
            providedSecretHashHex: inv1.inviteSecretHashHex,
            deviceId: m2Id.deviceId,
            publicKeyB64: m2Id.publicKeyB64,
            displayName: "Телефон",
            isTemporaryGuest: true,
            nowMs: baseNow + 250
        )
        do {
            _ = try access.authorizedSnapshot(spaceId: spaceId, requesterDeviceId: m1Id.deviceId, nowMs: baseNow + 300)
            check(false, "pending peer must not see catalog")
        } catch SharedSpaceAccessError.notAdmitted {
            check(true, "pending peer receives zero catalog before admission")
        }

        // Admit both (organizer assignment blocked)
        do {
            _ = try access.admitPendingMember(
                spaceId: spaceId,
                actorDeviceId: orgIdentity.deviceId,
                targetDeviceId: m1Id.deviceId,
                assignedRole: .organizer,
                nowMs: baseNow + 310
            )
            check(false, "cannot promote peer to organizer")
        } catch SharedSpaceAccessError.cannotAssignOrganizerRole {
            check(true, "organizer role assignment blocked")
        }
        try access.admitPendingMember(
            spaceId: spaceId,
            actorDeviceId: orgIdentity.deviceId,
            targetDeviceId: m1Id.deviceId,
            assignedRole: .member,
            nowMs: baseNow + 320
        )
        try access.admitPendingMember(
            spaceId: spaceId,
            actorDeviceId: orgIdentity.deviceId,
            targetDeviceId: m2Id.deviceId,
            assignedRole: .viewer,
            nowMs: baseNow + 330
        )

        let snap1 = try access.authorizedSnapshot(spaceId: spaceId, requesterDeviceId: m1Id.deviceId, nowMs: baseNow + 340)
        let snap2 = try access.authorizedSnapshot(spaceId: spaceId, requesterDeviceId: m2Id.deviceId, nowMs: baseNow + 350)
        check(snap1.space.spaceId == spaceId && snap2.space.spaceId == spaceId, "two admitted peers receive catalog")

        // Role permission matrix
        check(try access.canPerform(.addOwnItem, actorDeviceId: m1Id.deviceId, spaceId: spaceId, nowMs: baseNow + 400), "member can add own item")
        check(!(try access.canPerform(.unpublishOtherItem, actorDeviceId: m1Id.deviceId, targetItemAuthorId: orgIdentity.deviceId, spaceId: spaceId, nowMs: baseNow + 400)), "member cannot unpublish others item")
        check(!(try access.canPerform(.addOwnItem, actorDeviceId: m2Id.deviceId, spaceId: spaceId, nowMs: baseNow + 400)), "viewer cannot add item")
        check(try access.canPerform(.downloadFile, actorDeviceId: m2Id.deviceId, spaceId: spaceId, nowMs: baseNow + 400), "viewer can download file")
        check(try access.canPerform(.unpublishOtherItem, actorDeviceId: orgIdentity.deviceId, targetItemAuthorId: m1Id.deviceId, spaceId: spaceId, nowMs: baseNow + 400), "organizer can unpublish others item")
        check(!(try access.canPerform(.replaceOtherOriginal, actorDeviceId: orgIdentity.deviceId, targetItemAuthorId: m1Id.deviceId, spaceId: spaceId, nowMs: baseNow + 400)), "organizer cannot replace another peers original")

        let restartedAccess = SharedSpaceAccessController(store: try SharedSpaceStore(directoryURL: accessDir))
        for (controller, device, key, reason) in [
            (restartedAccess, outsiderId.deviceId, outsiderId.publicKeyB64, "unknown invite verifier"),
            (access, orgIdentity.deviceId, outsiderId.publicKeyB64, "organizer impersonation"),
            (access, m1Id.deviceId, outsiderId.publicKeyB64, "approved key replacement"),
            (access, outsiderId.deviceId, m1Id.publicKeyB64, "duplicate approved key")
        ] {
            let joined = try? controller.submitJoinRequest(
                spaceId: spaceId, inviteId: inv1.inviteId, providedSecretHashHex: inv1.inviteSecretHashHex,
                deviceId: device, publicKeyB64: key, displayName: "Guest", isTemporaryGuest: true,
                nowMs: baseNow + 420)
            check(joined == nil, "reject " + reason)
        }

        // Invite rotation revokes old link without kicking approved peers
        let inv2 = try access.rotateInvite(spaceId: spaceId, actorDeviceId: orgIdentity.deviceId, nowMs: baseNow + 500)
        do {
            _ = try access.submitJoinRequest(
                spaceId: spaceId,
                inviteId: inv1.inviteId,
                providedSecretHashHex: inv1.inviteSecretHashHex,
                deviceId: outsiderId.deviceId,
                publicKeyB64: outsiderId.publicKeyB64,
                displayName: "Опоздавший",
                isTemporaryGuest: true,
                nowMs: baseNow + 510
            )
            check(false, "rotated old invite must fail")
        } catch SharedSpaceAccessError.inviteRevoked {
            check(true, "old invite rejected after QR rotation")
        }
        check(inv2.inviteId != inv1.inviteId, "rotated invite has fresh ID")
        let stillOk = try access.authorizedSnapshot(spaceId: spaceId, requesterDeviceId: m1Id.deviceId, nowMs: baseNow + 520)
        check(stillOk.members.count == 3, "approved peers remain admitted after invite rotation")

        try verifyGuestMoves(directory: accessDir.appendingPathComponent("guest-moves"),
                             initial: accessStore.loadSpaceDocument(spaceId: spaceId)!,
                             member: m1Id, viewer: m2Id, now: baseNow + 525, check: check)

        try await verifyGuestZoneHost(check: check)
        try await verifyGuestZoneClient(check: check)
        try await verifyZoneDragArbitration(check: check)

        // Expiration boundary cases & restart check
        for ec in inviteCases.expiryCases {
            let expSubDir = accessDir.appendingPathComponent("exp-\(ec.name)", isDirectory: true)
            let expStore = try SharedSpaceStore(directoryURL: expSubDir)
            let expCtrl = SharedSpaceAccessController(store: expStore)
            let ttl: Int64? = ec.expiresAtMs.map { ($0 - ec.createdAtMs) / 1000 }
            let expCreated = try expCtrl.createSpace(
                title: "Test \(ec.name)",
                mode: ec.mode,
                organizerIdentity: orgIdentity,
                organizerDisplayName: "Org",
                lifetimeSeconds: ttl,
                nowMs: ec.createdAtMs
            )
            // Reopen store to simulate app restart before evaluating expiration
            let reopenedStore = try SharedSpaceStore(directoryURL: expSubDir)
            let reopenedCtrl = SharedSpaceAccessController(store: reopenedStore)
            let actualState = try reopenedCtrl.evaluateExpiration(
                spaceId: expCreated.document.space.spaceId,
                nowMs: ec.checkAtMs
            )
            check(actualState == ec.expectState, "expiry case '\(ec.name)' after reopen")
        }

        // 11. Stage 7.3 Publication, Op Log, Conflicts, Tombstone, Journal Gap & 10k Pagination
        let syncURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures/stage7/sync-scenarios.json")
        let syncData = try JSONDecoder().decode(SyncScenariosBundle.self, from: try Data(contentsOf: syncURL))

        let syncEngine = SharedSpaceSyncEngine(store: accessStore, access: access)
        let srcRoot = accessDir.appendingPathComponent("publish-src", isDirectory: true)
        let outsideFile = accessDir.appendingPathComponent("outside-secret.txt")
        try Data("do-not-leak".utf8).write(to: outsideFile)

        for sf in syncData.syntheticFiles {
            let fURL = srcRoot.appendingPathComponent(sf.relPath)
            try FileManager.default.createDirectory(at: fURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x42, count: sf.sizeBytes).write(to: fURL)
        }
        let evilSymlink = srcRoot.appendingPathComponent("evil-escape.txt")
        try FileManager.default.createSymbolicLink(at: evilSymlink, withDestinationURL: outsideFile)

        let (pubReport, pubOps) = try syncEngine.prepareLocalPublish(
            spaceId: spaceId,
            identity: orgIdentity,
            urls: [srcRoot],
            nowMs: baseNow + 600
        )
        check(pubReport.createdBindings.count == syncData.syntheticFiles.count, "published metadata for all 3 synthetic files")
        check(pubReport.skippedPaths.count == 1, "skipped external symlink escape")
        for op in pubOps {
            _ = try syncEngine.applySignedOperation(spaceId: spaceId, operation: op, nowMs: baseNow + 610)
        }
        let docAfterPub = try accessStore.loadSpaceDocument(spaceId: spaceId)!
        let rawDocAfterPub = try String(contentsOf: accessDir.appendingPathComponent("spaces/\(spaceId).json"), encoding: .utf8)
        check(!rawDocAfterPub.contains(srcRoot.path), "published space catalog contains zero local filesystem paths")

        // Create a shared note & test duplicate op + concurrent note/position conflicts + tombstone
        let noteId = "itm-note-sync-1"
        let jsonEnc = JSONEncoder()
        let noteItem = SpaceItem(
            itemId: noteId,
            spaceId: spaceId,
            kind: .note,
            authorDeviceId: m1Id.deviceId,
            parentFolderId: nil,
            title: "Заметка площадки",
            noteText: syncData.initialNoteText,
            linkURL: nil,
            file: nil,
            boardPosition: syncData.initialPosition,
            revision: 1,
            createdAtMs: baseNow + 700,
            updatedAtMs: baseNow + 700,
            deleted: false
        )
        let createNoteOp = try m1Id.signOperation(
            SpaceOperation(
                opId: "op-create-note-1",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: m1Id.deviceId,
                baseItemRevision: 0,
                action: .createItem,
                targetItemId: noteId,
                accessGeneration: docAfterPub.space.accessGeneration,
                createdAtMs: baseNow + 700,
                payloadJson: String(decoding: try jsonEnc.encode(SharedSpaceCreateItemPayload(item: noteItem)), as: UTF8.self),
                signatureB64: ""
            )
        )
        let firstCreate = try syncEngine.applySignedOperation(spaceId: spaceId, operation: createNoteOp, nowMs: baseNow + 710)
        let dupCreate = try syncEngine.applySignedOperation(spaceId: spaceId, operation: createNoteOp, nowMs: baseNow + 715)
        check({ if case .applied = firstCreate, case .duplicate = dupCreate { return true } else { return false } }(),
              "duplicate create_item op_id handled idempotently")

        // Winner note update (rev 1 -> 2), then stale note update (base rev 1) -> .noteConflict
        let winNoteOp = try m1Id.signOperation(
            SpaceOperation(
                opId: "op-note-win",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: m1Id.deviceId,
                baseItemRevision: 1,
                action: .updateNote,
                targetItemId: noteId,
                accessGeneration: docAfterPub.space.accessGeneration,
                createdAtMs: baseNow + 720,
                payloadJson: String(decoding: try jsonEnc.encode(SharedSpaceUpdateNotePayload(noteText: syncData.winnerNoteText)), as: UTF8.self),
                signatureB64: ""
            )
        )
        _ = try syncEngine.applySignedOperation(spaceId: spaceId, operation: winNoteOp, nowMs: baseNow + 725)

        let staleNoteOp = try m1Id.signOperation(
            SpaceOperation(
                opId: "op-note-stale",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: m1Id.deviceId,
                baseItemRevision: 1,
                action: .updateNote,
                targetItemId: noteId,
                accessGeneration: docAfterPub.space.accessGeneration,
                createdAtMs: baseNow + 730,
                payloadJson: String(decoding: try jsonEnc.encode(SharedSpaceUpdateNotePayload(noteText: syncData.staleNoteText)), as: UTF8.self),
                signatureB64: ""
            )
        )
        let noteOutcome = try syncEngine.applySignedOperation(spaceId: spaceId, operation: staleNoteOp, nowMs: baseNow + 735)
        check(
            noteOutcome == .noteConflict(
                itemId: noteId,
                serverRevision: 2,
                serverText: syncData.winnerNoteText,
                rejectedDraftText: syncData.staleNoteText
            ),
            "concurrent note edit returns conflict preserving server text and rejected draft"
        )

        // Move item winner (rev 2 -> 3), then stale move -> .positionConflict
        let winMoveOp = try m1Id.signOperation(
            SpaceOperation(
                opId: "op-move-win",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: m1Id.deviceId,
                baseItemRevision: 2,
                action: .moveItem,
                targetItemId: noteId,
                accessGeneration: docAfterPub.space.accessGeneration,
                createdAtMs: baseNow + 740,
                payloadJson: String(decoding: try jsonEnc.encode(SharedSpaceMoveItemPayload(parentFolderId: nil, boardPosition: syncData.acceptedPosition)), as: UTF8.self),
                signatureB64: ""
            )
        )
        _ = try syncEngine.applySignedOperation(spaceId: spaceId, operation: winMoveOp, nowMs: baseNow + 745)
        let staleMoveOp = try m1Id.signOperation(
            SpaceOperation(
                opId: "op-move-stale",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: m1Id.deviceId,
                baseItemRevision: 1,
                action: .moveItem,
                targetItemId: noteId,
                accessGeneration: docAfterPub.space.accessGeneration,
                createdAtMs: baseNow + 750,
                payloadJson: String(decoding: try jsonEnc.encode(SharedSpaceMoveItemPayload(parentFolderId: nil, boardPosition: syncData.stalePosition)), as: UTF8.self),
                signatureB64: ""
            )
        )
        let moveOutcome = try syncEngine.applySignedOperation(spaceId: spaceId, operation: staleMoveOp, nowMs: baseNow + 755)
        check(
            moveOutcome == .positionConflict(itemId: noteId, serverRevision: 3, acceptedPosition: syncData.acceptedPosition),
            "stale card drag returns position conflict with accepted position"
        )

        // Unpublish/delete item -> blocks stale update AND never resurrects in client replica
        let delOp = try orgIdentity.signOperation(
            SpaceOperation(
                opId: "op-del-note",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: orgIdentity.deviceId,
                baseItemRevision: 3,
                action: .unpublishItem,
                targetItemId: noteId,
                accessGeneration: docAfterPub.space.accessGeneration,
                createdAtMs: baseNow + 760,
                payloadJson: "{}",
                signatureB64: ""
            )
        )
        _ = try syncEngine.applySignedOperation(spaceId: spaceId, operation: delOp, nowMs: baseNow + 765)
        let afterDelOutcome = try syncEngine.applySignedOperation(spaceId: spaceId, operation: staleNoteOp, nowMs: baseNow + 770)
        check(afterDelOutcome == .rejectedDeleted(itemId: noteId), "stale op rejected after item unpublished")

        // Delta catch-up and journal gap recovery on ClientReplica
        let replica = SharedSpaceClientReplica()
        let initialPages = try syncEngine.buildAllSnapshotPages(spaceId: spaceId, requesterDeviceId: m1Id.deviceId, nowMs: baseNow + 780)
        let currentDoc = try accessStore.loadSpaceDocument(spaceId: spaceId)!
        replica.replaceWithSnapshotPages(initialPages, atSequence: currentDoc.opLog.last?.sequence ?? 0)
        // Replaying old create_item into replica must NOT resurrect deleted note
        replica.applyDeltaOperation(createNoteOp)
        check(!replica.visibleItems.contains(where: { $0.itemId == noteId }), "unpublished card does not resurrect on replica")

        // Simulate compacted journal gap -> fetchDelta returns .snapshotRequired
        var gapDoc = currentDoc
        gapDoc.compactedThroughSequence = 100
        try accessStore.saveSpaceDocument(gapDoc)
        let deltaCheck = try syncEngine.fetchDelta(spaceId: spaceId, requesterDeviceId: m1Id.deviceId, sinceSequence: 3, nowMs: baseNow + 790)
        check({ if case .snapshotRequired = deltaCheck { return true } else { return false } }(),
              "journal gap returns .snapshotRequired")

        // 10,000-card catalog pagination benchmark (zero original bytes)
        let benchCreated = try access.createSpace(
            title: "Bench 10k",
            mode: .folder,
            organizerIdentity: orgIdentity,
            organizerDisplayName: "BenchOrg",
            nowMs: baseNow
        )
        let benchSpaceId = benchCreated.document.space.spaceId
        var benchDoc = try accessStore.loadSpaceDocument(spaceId: benchSpaceId)!
        benchDoc.items.reserveCapacity(10_000)
        for i in 0..<10_000 {
            benchDoc.items.append(
                SpaceItem(
                    itemId: "bench-itm-\(i)",
                    spaceId: benchSpaceId,
                    kind: .file,
                    authorDeviceId: orgIdentity.deviceId,
                    parentFolderId: nil,
                    title: "Clip_\(i).mov",
                    noteText: nil,
                    linkURL: nil,
                    file: SpaceFileMetadata(
                        sourceDeviceId: orgIdentity.deviceId,
                        displayName: "Clip_\(i).mov",
                        relativePath: "Batch/Clip_\(i).mov",
                        sizeBytes: 1_048_576,
                        mimeType: "video/quicktime",
                        contentVersion: "v1-1048576",
                        sha256Hex: nil,
                        availability: .available,
                        thumbnailRef: nil,
                        thumbnailWidth: nil,
                        thumbnailHeight: nil,
                        thumbnailBytes: nil
                    ),
                    boardPosition: nil,
                    revision: 1,
                    createdAtMs: baseNow + Int64(i),
                    updatedAtMs: baseNow + Int64(i),
                    deleted: false
                )
            )
        }
        try accessStore.saveSpaceDocument(benchDoc)

        let benchStart = DispatchTime.now().uptimeNanoseconds
        let benchPages = try syncEngine.buildAllSnapshotPages(spaceId: benchSpaceId, requesterDeviceId: orgIdentity.deviceId, nowMs: baseNow + 1000)
        let benchElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - benchStart) / 1_000_000.0
        var totalPagedItems = 0
        var maxPageBytes = 0
        var totalWireBytes = 0
        for p in benchPages {
            totalPagedItems += p.items.count
            let bytes = try JSONEncoder().encode(p).count
            maxPageBytes = max(maxPageBytes, bytes)
            totalWireBytes += bytes
        }
        check(
            totalPagedItems == 10_000 && maxPageBytes <= SharedSpaceLimits.current.maxSnapshotPageBytes,
            "10,000-card pagination keeps all \(benchPages.count) pages <= 512 KiB (maxPageBytes=\(maxPageBytes), totalWireBytes=\(totalWireBytes), elapsedMs=\(String(format: "%.1f", benchElapsedMs)))"
        )

        // 12. Stage 7.4 Direct Retrieval, Resume, Relink, Revocation, Lease Expiry, TOCTOU & >4 GiB Math
        let transferCasesURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures/stage7/transfer-cases.json")
        let transferCases = try JSONDecoder().decode(
            TransferCasesBundle.self,
            from: try Data(contentsOf: transferCasesURL)
        )

        let xferSpaceCreated = try access.createSpace(
            title: "Transfer Space",
            mode: .folder,
            organizerIdentity: orgIdentity,
            organizerDisplayName: "Org",
            nowMs: baseNow
        )
        let xSpaceId = xferSpaceCreated.document.space.spaceId
        try access.submitJoinRequest(
            spaceId: xSpaceId,
            inviteId: xferSpaceCreated.inviteLink.inviteId,
            providedSecretHashHex: xferSpaceCreated.inviteLink.inviteSecretHashHex,
            deviceId: m1Id.deviceId,
            publicKeyB64: m1Id.publicKeyB64,
            displayName: "Boris",
            isTemporaryGuest: false,
            nowMs: baseNow + 10
        )
        try access.admitPendingMember(
            spaceId: xSpaceId,
            actorDeviceId: orgIdentity.deviceId,
            targetDeviceId: m1Id.deviceId,
            assignedRole: .member,
            nowMs: baseNow + 20
        )
        try access.submitJoinRequest(
            spaceId: xSpaceId,
            inviteId: xferSpaceCreated.inviteLink.inviteId,
            providedSecretHashHex: xferSpaceCreated.inviteLink.inviteSecretHashHex,
            deviceId: m2Id.deviceId,
            publicKeyB64: m2Id.publicKeyB64,
            displayName: "Anya",
            isTemporaryGuest: false,
            nowMs: baseNow + 30
        )
        try access.admitPendingMember(
            spaceId: xSpaceId,
            actorDeviceId: orgIdentity.deviceId,
            targetDeviceId: m2Id.deviceId,
            assignedRole: .member,
            nowMs: baseNow + 40
        )

        let ownerSourceDir = accessDir.appendingPathComponent("xfer-owner-src", isDirectory: true)
        let destDir = accessDir.appendingPathComponent("xfer-dest", isDirectory: true)
        try FileManager.default.createDirectory(at: ownerSourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        var fileURLs: [URL] = []
        for spec in transferCases.files {
            let fURL = ownerSourceDir.appendingPathComponent(spec.relPath)
            try FileManager.default.createDirectory(at: fURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            var bytes = Data(count: spec.sizeBytes)
            for idx in 0..<spec.sizeBytes {
                bytes[idx] = spec.seedByte &+ UInt8((idx * Int(spec.stride)) & 0xff)
            }
            try bytes.write(to: fURL)
            fileURLs.append(fURL)
        }

        let (_, pubXferOps) = try syncEngine.prepareLocalPublish(
            spaceId: xSpaceId,
            identity: m1Id,
            urls: [ownerSourceDir.appendingPathComponent("Проект", isDirectory: true)],
            nowMs: baseNow + 100
        )
        for op in pubXferOps {
            _ = try syncEngine.applySignedOperation(spaceId: xSpaceId, operation: op, nowMs: baseNow + 110)
        }
        let xEngine = SharedSpaceTransferEngine(store: accessStore)
        let docX = try accessStore.loadSpaceDocument(spaceId: xSpaceId)!
        let publishedFiles = docX.items.filter { $0.kind == .file }
        check(publishedFiles.count == 3, "3 owner files published for selective retrieval")
        for f in publishedFiles {
            _ = try xEngine.cacheBindingSha256(spaceId: xSpaceId, itemId: f.itemId)
        }
        let bindingsMap = Dictionary(
            uniqueKeysWithValues: (try accessStore.loadLocalBindings(spaceId: xSpaceId)).map { ($0.itemId, $0) }
        )

        // 12a. Download 1-of-3 with interruption + verified resume + zero extra bindings on recipient
        let selectedItem = publishedFiles[0]
        var selectedBinding = bindingsMap[selectedItem.itemId]!
        let checkpointURL = accessDir.appendingPathComponent("xfer-cp-0.json")
        let grant1 = try xEngine.issueTransferGrant(
            spaceId: xSpaceId,
            itemId: selectedItem.itemId,
            requesterDeviceId: m2Id.deviceId,
            organizerIdentity: orgIdentity,
            nowMs: baseNow + 200
        )

        var interruptedAsExpected = false
        do {
            _ = try xEngine.executeDirectTransfer(
                grant: grant1,
                organizerPublicKeyB64: orgIdentity.publicKeyB64,
                expectedSpaceId: xSpaceId,
                expectedAccessGeneration: docX.space.accessGeneration,
                expectedRequesterDeviceId: m2Id.deviceId,
                ownerBinding: selectedBinding,
                fileMetadata: selectedItem.file!,
                destinationDirectory: destDir,
                checkpointURL: checkpointURL,
                nowProvider: { baseNow + 210 },
                interruptAfterBytes: transferCases.interruptAfterBytes
            )
        } catch SharedSpaceTransferError.ioFailed("connection_interrupted") {
            interruptedAsExpected = true
        }
        check(interruptedAsExpected && FileManager.default.fileExists(atPath: checkpointURL.path), "mid-transfer drop saves verified resume checkpoint")

        let grant1Resume = try xEngine.issueTransferGrant(
            spaceId: xSpaceId,
            itemId: selectedItem.itemId,
            requesterDeviceId: m2Id.deviceId,
            organizerIdentity: orgIdentity,
            nowMs: baseNow + 300
        )
        let metricsResumed = try xEngine.executeDirectTransfer(
            grant: grant1Resume,
            organizerPublicKeyB64: orgIdentity.publicKeyB64,
            expectedSpaceId: xSpaceId,
            expectedAccessGeneration: docX.space.accessGeneration,
            expectedRequesterDeviceId: m2Id.deviceId,
            ownerBinding: selectedBinding,
            fileMetadata: selectedItem.file!,
            destinationDirectory: destDir,
            checkpointURL: checkpointURL,
            nowProvider: { baseNow + 310 }
        )
        let expectedSha0 = try SharedSpaceTransferEngine.sha256HexOfFile(at: URL(fileURLWithPath: selectedBinding.localPath))
        check(
            metricsResumed.resumedFromOffset == transferCases.interruptAfterBytes
                && metricsResumed.retransmittedBytes == 0
                && metricsResumed.verifiedSha256Hex == expectedSha0,
            "resumed 1-of-3 transfer matches SHA-256 cleanly (resumedFrom=\(metricsResumed.resumedFromOffset))"
        )
        check(!FileManager.default.fileExists(atPath: destDir.appendingPathComponent(publishedFiles[1].file!.relativePath).path), "unselected file 2 never transferred")

        // Second download collision handling preserves first copy
        let grantDup = try xEngine.issueTransferGrant(
            spaceId: xSpaceId,
            itemId: selectedItem.itemId,
            requesterDeviceId: m2Id.deviceId,
            organizerIdentity: orgIdentity,
            nowMs: baseNow + 320
        )
        let dupMetrics = try xEngine.executeDirectTransfer(
            grant: grantDup,
            organizerPublicKeyB64: orgIdentity.publicKeyB64,
            expectedSpaceId: xSpaceId,
            expectedAccessGeneration: docX.space.accessGeneration,
            expectedRequesterDeviceId: m2Id.deviceId,
            ownerBinding: selectedBinding,
            fileMetadata: selectedItem.file!,
            destinationDirectory: destDir,
            nowProvider: { baseNow + 330 }
        )
        check(dupMetrics.finalURL != metricsResumed.finalURL && dupMetrics.finalURL.lastPathComponent.contains("(2)"), "filename collision creates unique copy without overwriting")

        // 12b. Mid-transfer revocation & organizer lease expiry (120s)
        let item2 = publishedFiles[1]
        let binding2 = bindingsMap[item2.itemId]!
        let grantRevoke = try xEngine.issueTransferGrant(
            spaceId: xSpaceId,
            itemId: item2.itemId,
            requesterDeviceId: m2Id.deviceId,
            organizerIdentity: orgIdentity,
            nowMs: baseNow + 400
        )
        var chunksSentRevoke = 0
        var revokedLatency: Double? = nil
        do {
            _ = try xEngine.executeDirectTransfer(
                grant: grantRevoke,
                organizerPublicKeyB64: orgIdentity.publicKeyB64,
                expectedSpaceId: xSpaceId,
                expectedAccessGeneration: docX.space.accessGeneration,
                expectedRequesterDeviceId: m2Id.deviceId,
                ownerBinding: binding2,
                fileMetadata: item2.file!,
                destinationDirectory: destDir,
                isRevoked: { chunksSentRevoke >= 1 },
                nowProvider: { baseNow + 410 },
                onChunkTransferred: { _, _ in chunksSentRevoke += 1 }
            )
        } catch SharedSpaceTransferError.revokedDuringTransfer(let latencyMs) {
            revokedLatency = latencyMs
        }
        check(revokedLatency != nil, "mid-transfer revocation aborts immediately (latencyMs=\(String(format: "%.3f", revokedLatency ?? -1)))")

        // Lease expiry > 120s pauses cleanly
        var chunksLease = 0
        var leasePaused = false
        do {
            _ = try xEngine.executeDirectTransfer(
                grant: grantRevoke,
                organizerPublicKeyB64: orgIdentity.publicKeyB64,
                expectedSpaceId: xSpaceId,
                expectedAccessGeneration: docX.space.accessGeneration,
                expectedRequesterDeviceId: m2Id.deviceId,
                ownerBinding: binding2,
                fileMetadata: item2.file!,
                destinationDirectory: destDir,
                nowProvider: { chunksLease >= 1 ? grantRevoke.expiresAtMs + 1 : baseNow + 410 },
                onChunkTransferred: { _, _ in chunksLease += 1 }
            )
        } catch SharedSpaceTransferError.leaseExpiredPaused {
            leasePaused = true
        }
        check(leasePaused, "expired 120s organizer lease pauses transfer cleanly")

        // 12c. Swapped SSD with identical volumeName -> .volumeDisconnected
        check(
            xEngine.inspectLocalBinding(selectedBinding, currentVolumeId: "different-uuid-same-label") == .volumeDisconnected,
            "swapped volume with same name detected as .volumeDisconnected"
        )

        // 12d. Same-size replacement blocks stale resume & fails inspectLocalBinding with .versionChanged
        let oldPart = destDir.appendingPathComponent(selectedItem.file!.relativePath + ".downdone-part")
        try Data(repeating: 0x41, count: 65_536).write(to: oldPart)
        try JSONEncoder().encode(
            SharedSpaceResumeCheckpoint(
                spaceId: xSpaceId,
                itemId: selectedItem.itemId,
                contentVersion: "v0-stale",
                totalBytes: selectedItem.file!.sizeBytes,
                receivedBytes: 65_536,
                tailSha256Hex: String(repeating: "a", count: 64)
            )
        ).write(to: checkpointURL)
        var cleanRestartTriggered = false
        do {
            _ = try xEngine.executeDirectTransfer(
                grant: grant1Resume,
                organizerPublicKeyB64: orgIdentity.publicKeyB64,
                expectedSpaceId: xSpaceId,
                expectedAccessGeneration: docX.space.accessGeneration,
                expectedRequesterDeviceId: m2Id.deviceId,
                ownerBinding: selectedBinding,
                fileMetadata: selectedItem.file!,
                destinationDirectory: destDir,
                checkpointURL: checkpointURL,
                nowProvider: { baseNow + 450 }
            )
        } catch SharedSpaceTransferError.cleanRestartRequired {
            cleanRestartTriggered = true
        }
        check(cleanRestartTriggered, "version mismatch blocks stale resume with .cleanRestartRequired")

        // Same-size overwrite on owner source file -> .versionChanged
        let origData = try Data(contentsOf: URL(fileURLWithPath: selectedBinding.localPath))
        try Data(repeating: transferCases.sameSizeReplacementSeedByte, count: origData.count).write(
            to: URL(fileURLWithPath: selectedBinding.localPath)
        )
        check(xEngine.inspectLocalBinding(selectedBinding) == .versionChanged, "same-size content replacement detected as .versionChanged")
        // Restore original bytes & test moved file + relink
        try origData.write(to: URL(fileURLWithPath: selectedBinding.localPath))
        let movedURL = accessDir.appendingPathComponent("moved-clip.bin")
        try FileManager.default.moveItem(at: URL(fileURLWithPath: selectedBinding.localPath), to: movedURL)
        check(xEngine.inspectLocalBinding(selectedBinding) == .fileMoved, "moved owner file detected as .fileMoved")
        let relinkOk = try xEngine.relinkLocalFile(
            spaceId: xSpaceId,
            itemId: selectedItem.itemId,
            candidateURL: movedURL,
            candidateVolumeId: selectedBinding.volumeIdentifier,
            candidateVolumeName: selectedBinding.volumeName,
            nowMs: baseNow + 500
        )
        check({ if case .restored = relinkOk { return true } else { return false } }(), "relink with matching SHA-256 restores binding")
        let wrongRelinkURL = accessDir.appendingPathComponent("different-clip.bin")
        try Data(repeating: transferCases.sameSizeReplacementSeedByte, count: 1024).write(to: wrongRelinkURL)
        let relinkDiff = try xEngine.relinkLocalFile(
            spaceId: xSpaceId,
            itemId: selectedItem.itemId,
            candidateURL: wrongRelinkURL,
            candidateVolumeId: selectedBinding.volumeIdentifier,
            candidateVolumeName: selectedBinding.volumeName,
            nowMs: baseNow + 510
        )
        check({ if case .differentContent = relinkDiff { return true } else { return false } }(), "relink with different content requires new version")

        // Refresh binding3 and test owner file modified during read (TOCTOU) + >4 GiB math
        let item3 = publishedFiles[2]
        let binding3 = bindingsMap[item3.itemId]!
        let grantToctou = try xEngine.issueTransferGrant(
            spaceId: xSpaceId,
            itemId: item3.itemId,
            requesterDeviceId: m2Id.deviceId,
            organizerIdentity: orgIdentity,
            nowMs: baseNow + 600
        )
        var toctouCaught = false
        do {
            _ = try xEngine.executeDirectTransfer(
                grant: grantToctou,
                organizerPublicKeyB64: orgIdentity.publicKeyB64,
                expectedSpaceId: xSpaceId,
                expectedAccessGeneration: docX.space.accessGeneration,
                expectedRequesterDeviceId: m2Id.deviceId,
                ownerBinding: binding3,
                fileMetadata: item3.file!,
                destinationDirectory: destDir,
                chunkSize: 16_384,
                nowProvider: { baseNow + 610 },
                mutateSourceMidReadAfterBytes: 16_384
            )
        } catch SharedSpaceTransferError.modifiedDuringRead {
            toctouCaught = true
        }
        check(toctouCaught, "owner file mutated during read caught as .modifiedDuringRead")

        // Insufficient disk space check
        var noSpaceCaught = false
        do {
            _ = try xEngine.executeDirectTransfer(
                grant: grantDup,
                organizerPublicKeyB64: orgIdentity.publicKeyB64,
                expectedSpaceId: xSpaceId,
                expectedAccessGeneration: docX.space.accessGeneration,
                expectedRequesterDeviceId: m2Id.deviceId,
                ownerBinding: (try accessStore.loadLocalBindings(spaceId: xSpaceId)).first { $0.itemId == selectedItem.itemId }!,
                fileMetadata: selectedItem.file!,
                destinationDirectory: destDir,
                availableDiskBytes: 1024,
                nowProvider: { baseNow + 335 }
            )
        } catch SharedSpaceTransferError.insufficientDiskSpace {
            noSpaceCaught = true
        }
        check(noSpaceCaught, "insufficient destination disk space rejected cleanly")

        // >4 GiB 64-bit offset math verification
        let largeCheck = try SharedSpaceTransferEngine.verifyLargeOffset64BitMath(
            virtualSizeBytes: transferCases.largeOffsetCase.virtualSizeBytes,
            resumeOffset: transferCases.largeOffsetCase.resumeOffset
        )
        check(
            largeCheck.remainingBytes == transferCases.largeOffsetCase.expectedRemainingBytes
                && largeCheck.tailWindowStart == transferCases.largeOffsetCase.expectedTailWindowStart
                && largeCheck.tailWindowLength == transferCases.largeOffsetCase.expectedTailWindowLength,
            ">4 GiB 64-bit resume/tail offset calculation verified cleanly"
        )

        // 13. Stage 7.5 UI Sorting Fixture Parity & SharedSpacesManager Restart/Relink Flow
        let uiSortingURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures/stage7/ui-sorting-cases.json")
        let uiSorting = try JSONDecoder().decode(
            UISortingCasesBundle.self,
            from: try Data(contentsOf: uiSortingURL)
        )
        let sortMembersMap = Dictionary(uniqueKeysWithValues: uiSorting.members.map { ($0.deviceId, $0) })
        let sortedByName = SharedSpacesManager.sortAndFilterItems(
            uiSorting.items,
            membersById: sortMembersMap,
            parentFolderId: nil,
            searchQuery: "",
            sortOrder: .name,
            ascending: true
        )
        check(
            sortedByName.map(\.itemId) == uiSorting.expectedNameAscIds,
            "Swift UI sorting matches cross-platform name ascending fixture"
        )
        let sortedBySizeDesc = SharedSpacesManager.sortAndFilterItems(
            uiSorting.items,
            membersById: sortMembersMap,
            parentFolderId: nil,
            searchQuery: "",
            sortOrder: .size,
            ascending: false
        )
        check(
            sortedBySizeDesc.map(\.itemId) == uiSorting.expectedSizeDescIds,
            "Swift UI sorting matches cross-platform size descending fixture"
        )
        check(
            uiSorting.allAvailabilities.count == SpaceFileAvailability.allCases.count,
            "all 8 SpaceFileAvailability states covered"
        )

        await MainActor.run { () -> Void in
            do {
                let mgrDir = accessDir.appendingPathComponent("mgr-75", isDirectory: true)
                let mgrKeyStore = InMemorySharedSpaceKeyStore()
                let mgr = SharedSpacesManager(storeDirectoryURL: mgrDir, keyStore: mgrKeyStore)
                let folderCreated = try mgr.createSpace(
                    title: "Материалы студии",
                    mode: .folder,
                    organizerDisplayName: "Аня · Mac",
                    nowMs: baseNow
                )
                let fid = folderCreated.document.space.spaceId
                let pubURL = accessDir.appendingPathComponent("studio-sample.txt")
                try Data("studio-sample-bytes".utf8).write(to: pubURL)
                _ = try mgr.publishLocalURLs(spaceId: fid, urls: [pubURL], nowMs: baseNow + 10)
                try mgr.setPreferredView(spaceId: fid, view: .board)

                // Simulate app restart with fresh manager pointing at same directory + keystore
                let restartedMgr = SharedSpacesManager(storeDirectoryURL: mgrDir, keyStore: mgrKeyStore)
                restartedMgr.reloadFromStore(nowMs: baseNow + 20)
                let reloadedDoc = restartedMgr.spaces.first { $0.space.spaceId == fid }
                check(
                    reloadedDoc?.space.mode == .folder
                        && reloadedDoc?.space.preferredView == .board
                        && reloadedDoc?.space.expiresAtMs == nil,
                    "view toggle (List -> Board) preserves persistent folder mode and persists across restart"
                )
                if let itemId = reloadedDoc?.items.first?.itemId {
                    let movedPath = accessDir.appendingPathComponent("studio-sample-moved.txt")
                    try FileManager.default.moveItem(at: pubURL, to: movedPath)
                    restartedMgr.refreshLocalBindingsHealth(spaceId: fid)
                    check(
                        restartedMgr.bindingHealthByItemId[itemId] == .fileMoved,
                        "restarted SharedSpacesManager detects moved file on reconnect"
                    )
                    let relinkRes = try restartedMgr.relinkItem(
                        spaceId: fid,
                        itemId: itemId,
                        candidateURL: movedPath,
                        nowMs: baseNow + 30
                    )
                    check(
                        { if case .restored = relinkRes { return true } else { return false } }()
                            && restartedMgr.bindingHealthByItemId[itemId] == .available,
                        "SharedSpacesManager relinks moved file and restores .available health"
                    )
                } else {
                    check(false, "expected published item after restart")
                }

                // 14. Stage 7.6 Board Mode, Notes, Safe Links, Stripped Thumbnails & Quick Notes Isolation
                let boardFixtureURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                    .appendingPathComponent("fixtures/stage7/board-and-web-cases.json")
                struct BoardCasesBundle: Decodable {
                    struct BoardCard: Decodable {
                        let itemId: String
                        let kind: SpaceItemKind
                        let title: String
                        let noteText: String?
                        let linkUrl: String?
                        let authorDeviceId: String
                        let boardX: Double
                        let boardY: Double
                        let boardWidth: Double
                        let boardHeight: Double
                        let boardZIndex: Int
                        enum CodingKeys: String, CodingKey {
                            case itemId = "item_id", kind, title
                            case noteText = "note_text", linkUrl = "link_url"
                            case authorDeviceId = "author_device_id"
                            case boardX = "board_x", boardY = "board_y"
                            case boardWidth = "board_width", boardHeight = "board_height"
                            case boardZIndex = "board_z_index"
                        }
                    }
                    struct Bounds: Decodable {
                        let minX: Double
                        let minY: Double
                        let maxX: Double
                        let maxY: Double
                        enum CodingKeys: String, CodingKey {
                            case minX = "min_x", minY = "min_y", maxX = "max_x", maxY = "max_y"
                        }
                    }
                    let spaceId: String
                    let boardCards: [BoardCard]
                    let expectedBounds: Bounds
                    let safeLinks: [String]
                    let unsafeLinks: [String]
                    let oversizedNoteChars: Int
                    enum CodingKeys: String, CodingKey {
                        case spaceId = "space_id", boardCards = "board_cards", expectedBounds = "expected_bounds"
                        case safeLinks = "safe_links", unsafeLinks = "unsafe_links"
                        case oversizedNoteChars = "oversized_note_chars"
                    }
                }
                let boardCases = try JSONDecoder().decode(
                    BoardCasesBundle.self,
                    from: try Data(contentsOf: boardFixtureURL)
                )
                let boardItems: [SpaceItem] = boardCases.boardCards.map { c in
                    SpaceItem(
                        itemId: c.itemId,
                        spaceId: boardCases.spaceId,
                        kind: c.kind,
                        authorDeviceId: c.authorDeviceId,
                        parentFolderId: nil,
                        title: c.title,
                        noteText: c.noteText,
                        linkURL: c.linkUrl,
                        file: nil,
                        boardPosition: SpaceBoardPosition(
                            x: c.boardX,
                            y: c.boardY,
                            width: c.boardWidth,
                            height: c.boardHeight,
                            zIndex: c.boardZIndex
                        ),
                        revision: 1,
                        createdAtMs: baseNow,
                        updatedAtMs: baseNow,
                        deleted: false
                    )
                }
                let bounds = SharedSpacesManager.computeBoardBounds(items: boardItems)
                check(
                    bounds?.minX == boardCases.expectedBounds.minX
                        && bounds?.minY == boardCases.expectedBounds.minY
                        && bounds?.maxX == boardCases.expectedBounds.maxX
                        && bounds?.maxY == boardCases.expectedBounds.maxY,
                    "board Show All bounding box matches cross-platform fixture"
                )

                // Note + Link creation & unsafe rejection & Quick Notes separation
                let noteItem = try mgr.createNote(
                    spaceId: fid,
                    title: "Реквизиты сцены 🗒️",
                    noteText: "<script>alert(1)</script> Освещение готово",
                    nowMs: baseNow + 40
                )
                try mgr.updateNote(
                    spaceId: fid,
                    itemId: noteItem.itemId,
                    noteText: "Обновлённый текст заметки",
                    nowMs: baseNow + 45
                )
                try mgr.moveItemOnBoard(
                    spaceId: fid,
                    itemId: noteItem.itemId,
                    position: SpaceBoardPosition(x: 420, y: 215, width: 260, height: 180, zIndex: 5),
                    nowMs: baseNow + 50
                )
                let movedReload = SharedSpacesManager(storeDirectoryURL: mgrDir, keyStore: mgrKeyStore)
                movedReload.reloadFromStore(nowMs: baseNow + 55)
                let persistedNote = movedReload.spaces.first { $0.space.spaceId == fid }?.items.first { $0.itemId == noteItem.itemId }
                check(
                    persistedNote?.boardPosition?.x == 420 && persistedNote?.boardPosition?.y == 215
                        && persistedNote?.noteText == "Обновлённый текст заметки",
                    "board note move and edit persist across store reload"
                )
                let quickNotesDir = accessDir.appendingPathComponent("quick-notes-check.json")
                let quickNotesStore = LANNotesStore(fileURL: quickNotesDir)
                check(
                    quickNotesStore.load().notes.isEmpty,
                    "Shared Space notes remain completely isolated from LAN Quick Notes store"
                )

                var unsafeRejected = 0
                for badURL in boardCases.unsafeLinks {
                    if (try? mgr.createLink(spaceId: fid, title: "bad", urlString: badURL, nowMs: baseNow + 60)) == nil {
                        unsafeRejected += 1
                    }
                }
                check(unsafeRejected == boardCases.unsafeLinks.count, "all unsafe link schemes rejected on createLink")
                let goodLink = try mgr.createLink(spaceId: fid, title: "Docs", urlString: boardCases.safeLinks[0], nowMs: baseNow + 65)
                check(goodLink.linkURL == boardCases.safeLinks[0], "safe https link accepted and saved")

                let oversizedNote = String(repeating: "я", count: boardCases.oversizedNoteChars)
                let oversizedRejected = (try? mgr.createNote(spaceId: fid, title: "TooBig", noteText: oversizedNote, nowMs: baseNow + 70)) == nil
                check(oversizedRejected, "oversized space note (>32 KiB UTF-8) rejected cleanly")

                // Stripped JPEG thumbnail test with EXIF + GPS metadata removal verification
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                let ctx = CGContext(
                    data: nil,
                    width: 960,
                    height: 640,
                    bitsPerComponent: 8,
                    bytesPerRow: 960 * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                ctx.setFillColor(red: 0.2, green: 0.55, blue: 0.85, alpha: 1.0)
                ctx.fill(CGRect(x: 0, y: 0, width: 960, height: 640))
                let rawCG = ctx.makeImage()!
                let exifImageURL = accessDir.appendingPathComponent("gps-sample.jpg")
                let dest = CGImageDestinationCreateWithURL(exifImageURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
                let metaProps: [CFString: Any] = [
                    kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "CanonCameraSecret"],
                    kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 55.7558, kCGImagePropertyGPSLongitude: 37.6173],
                ]
                CGImageDestinationAddImage(dest, rawCG, metaProps as CFDictionary)
                CGImageDestinationFinalize(dest)

                let strippedThumb = try SharedSpaceThumbnailGenerator.generateStrippedThumbnail(from: exifImageURL)
                let thumbSource = CGImageSourceCreateWithData(strippedThumb.jpegData as CFData, nil)!
                let outProps = (CGImageSourceCopyPropertiesAtIndex(thumbSource, 0, nil) as? [CFString: Any]) ?? [:]
                check(
                    max(strippedThumb.width, strippedThumb.height) <= 320
                        && strippedThumb.jpegData.count <= SharedSpaceLimits.current.maxThumbnailBytes
                        && outProps[kCGImagePropertyExifDictionary] == nil
                        && outProps[kCGImagePropertyGPSDictionary] == nil
                        && strippedThumb.jpegData.range(of: Data("CanonCameraSecret".utf8)) == nil,
                    "stripped thumbnail fits <=320px / <=128 KiB and contains zero EXIF or GPS metadata"
                )
            } catch {
                check(false, "SharedSpacesManager lifecycle test threw unexpected error: \(error)")
            }
        }

        await MainActor.run { () -> Void in
            do {
                // 15. Stage 7.7 Role Matrix, Change Role, Save Space, Leave Space & Close for All
                struct LifecycleBundle: Decodable {
                    struct RoleRow: Decodable {
                        let role: SpaceRole
                        let status: MembershipStatus
                        let isOwnItem: Bool
                        let actions: [String: Bool]
                        enum CodingKeys: String, CodingKey {
                            case role, status
                            case isOwnItem = "is_own_item"
                            case actions
                        }
                    }
                    struct SaveScenario: Decodable {
                        let initialMode: SpaceMode
                        let initialAccessGeneration: UInt64
                        let organizerDeviceId: String
                        let permanentMemberDeviceId: String
                        let temporaryGuestDeviceId: String
                        let pendingGuestDeviceId: String
                        let expectedMode: SpaceMode
                        let expectedExpiresAtMs: Int64?
                        let expectedAccessGeneration: UInt64
                        let expectedPermanentMemberStatus: MembershipStatus
                        let expectedTemporaryGuestStatus: MembershipStatus
                        let expectedPendingGuestStatus: MembershipStatus
                        enum CodingKeys: String, CodingKey {
                            case initialMode = "initial_mode"
                            case initialAccessGeneration = "initial_access_generation"
                            case organizerDeviceId = "organizer_device_id"
                            case permanentMemberDeviceId = "permanent_member_device_id"
                            case temporaryGuestDeviceId = "temporary_guest_device_id"
                            case pendingGuestDeviceId = "pending_guest_device_id"
                            case expectedMode = "expected_mode"
                            case expectedExpiresAtMs = "expected_expires_at_ms"
                            case expectedAccessGeneration = "expected_access_generation"
                            case expectedPermanentMemberStatus = "expected_permanent_member_status"
                            case expectedTemporaryGuestStatus = "expected_temporary_guest_status"
                            case expectedPendingGuestStatus = "expected_pending_guest_status"
                        }
                    }
                    struct CloseScenario: Decodable {
                        let spaceId: String
                        let reason: String
                        let preserveOriginalBytesUtf8: String
                        enum CodingKeys: String, CodingKey {
                            case spaceId = "space_id"
                            case reason
                            case preserveOriginalBytesUtf8 = "preserve_original_bytes_utf8"
                        }
                    }
                    let roleMatrix: [RoleRow]
                    let saveSpaceScenario: SaveScenario
                    let closeSpaceScenario: CloseScenario
                    enum CodingKeys: String, CodingKey {
                        case roleMatrix = "role_matrix"
                        case saveSpaceScenario = "save_space_scenario"
                        case closeSpaceScenario = "close_space_scenario"
                    }
                }

                let lifecycleURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                    .appendingPathComponent("fixtures/stage7/lifecycle-cases.json")
                let lifecycle = try JSONDecoder().decode(
                    LifecycleBundle.self,
                    from: try Data(contentsOf: lifecycleURL)
                )
                let lcDir = accessDir.appendingPathComponent("lifecycle-77", isDirectory: true)
                let lcStore = try SharedSpaceStore(directoryURL: lcDir)
                let lcAccess = SharedSpaceAccessController(store: lcStore)

                // Check all 7 role matrix rows directly against SharedSpaceAccessController.canPerform
                for (rowIdx, row) in lifecycle.roleMatrix.enumerated() {
                    let rowSpaceId = "spc-matrix-\(rowIdx)"
                    let actorId = "dev-actor-\(rowIdx)"
                    let orgId = row.role == .organizer ? actorId : "dev-org-matrix"
                    let otherAuthor = row.isOwnItem ? actorId : "dev-someone-else"
                    var members = [
                        SpaceDeviceMember(
                            deviceId: actorId,
                            publicKeyB64: orgIdentity.publicKeyB64,
                            displayName: "Actor \(rowIdx)",
                            deviceLabel: "macOS",
                            role: row.role,
                            status: row.status,
                            isTemporaryGuest: false,
                            joinedAtMs: baseNow,
                            lastSeenAtMs: baseNow,
                            accessGeneration: 1
                        )
                    ]
                    if orgId != actorId {
                        members.insert(
                            SpaceDeviceMember(
                                deviceId: orgId,
                                publicKeyB64: orgIdentity.publicKeyB64,
                                displayName: "Org",
                                deviceLabel: "macOS",
                                role: .organizer,
                                status: .approved,
                                isTemporaryGuest: false,
                                joinedAtMs: baseNow,
                                lastSeenAtMs: baseNow,
                                accessGeneration: 1
                            ),
                            at: 0
                        )
                    }
                    try lcStore.saveSpaceDocument(
                        SharedSpaceDocument(
                            space: SharedSpace(
                                spaceId: rowSpaceId,
                                title: "Matrix \(rowIdx)",
                                organizerDeviceId: orgId,
                                mode: .folder,
                                preferredView: .list,
                                state: .active,
                                createdAtMs: baseNow,
                                expiresAtMs: nil,
                                catalogRevision: 1,
                                accessGeneration: 1,
                                lastSyncedAtMs: nil
                            ),
                            members: members,
                            items: [],
                            opLog: [],
                            invites: []
                        )
                    )
                    let actionMap: [(String, SharedSpaceAccessAction)] = [
                        ("read_catalog", .readCatalog),
                        ("download_file", .downloadFile),
                        ("add_own_item", .addOwnItem),
                        ("edit_own_item", .editOwnItem),
                        ("unpublish_own_item", .unpublishOwnItem),
                        ("unpublish_other_item", .unpublishOtherItem),
                        ("change_roles", .changeRoles),
                        ("remove_member", .removeMember),
                        ("save_space", .saveSpace),
                        ("close_space", .closeSpace),
                        ("replace_other_original", .replaceOtherOriginal),
                    ]
                    for (key, act) in actionMap {
                        let expected = row.actions[key]!
                        let actual = try lcAccess.canPerform(
                            act,
                            actorDeviceId: actorId,
                            targetItemAuthorId: otherAuthor,
                            spaceId: rowSpaceId,
                            nowMs: baseNow + 5
                        )
                        check(
                            actual == expected,
                            "role matrix [\(row.role.rawValue)/\(row.status.rawValue)/own=\(row.isOwnItem)] action \(key) == \(expected)"
                        )
                    }
                }

                // Save Space + Change Role + Leave + Close for All
                let permIdentity = try SharedSpaceDeviceIdentity.loadOrCreate(using: InMemorySharedSpaceKeyStore())
                let guestIdentity = try SharedSpaceDeviceIdentity.loadOrCreate(using: InMemorySharedSpaceKeyStore())
                let s77 = lifecycle.saveSpaceScenario
                let boardSpaceId = "spc-save-77"
                try lcStore.saveSpaceDocument(
                    SharedSpaceDocument(
                        space: SharedSpace(
                            spaceId: boardSpaceId,
                            title: "Temporarily Shared Board",
                            organizerDeviceId: s77.organizerDeviceId,
                            mode: s77.initialMode,
                            preferredView: .board,
                            state: .active,
                            createdAtMs: baseNow,
                            expiresAtMs: baseNow + 86_400_000,
                            catalogRevision: 1,
                            accessGeneration: s77.initialAccessGeneration,
                            lastSyncedAtMs: nil
                        ),
                        members: [
                            SpaceDeviceMember(
                                deviceId: s77.organizerDeviceId,
                                publicKeyB64: orgIdentity.publicKeyB64,
                                displayName: "Org",
                                deviceLabel: "macOS",
                                role: .organizer,
                                status: .approved,
                                isTemporaryGuest: false,
                                joinedAtMs: baseNow,
                                lastSeenAtMs: baseNow,
                                accessGeneration: 1
                            ),
                            SpaceDeviceMember(
                                deviceId: s77.permanentMemberDeviceId,
                                publicKeyB64: permIdentity.publicKeyB64,
                                displayName: "Permanent Peer",
                                deviceLabel: "Windows",
                                role: .viewer,
                                status: .approved,
                                isTemporaryGuest: false,
                                joinedAtMs: baseNow,
                                lastSeenAtMs: baseNow,
                                accessGeneration: 1
                            ),
                            SpaceDeviceMember(
                                deviceId: s77.temporaryGuestDeviceId,
                                publicKeyB64: guestIdentity.publicKeyB64,
                                displayName: "Temp Browser Guest",
                                deviceLabel: "Safari",
                                role: .viewer,
                                status: .approved,
                                isTemporaryGuest: true,
                                joinedAtMs: baseNow,
                                lastSeenAtMs: baseNow,
                                accessGeneration: 1
                            ),
                            SpaceDeviceMember(
                                deviceId: s77.pendingGuestDeviceId,
                                publicKeyB64: guestIdentity.publicKeyB64,
                                displayName: "Pending Guest",
                                deviceLabel: "Chrome",
                                role: .viewer,
                                status: .pending,
                                isTemporaryGuest: true,
                                joinedAtMs: baseNow,
                                lastSeenAtMs: baseNow,
                                accessGeneration: 1
                            ),
                        ],
                        items: [],
                        opLog: [],
                        invites: [
                            SpaceInviteRecord(
                                inviteId: "inv-temp-77",
                                spaceId: boardSpaceId,
                                defaultRole: .viewer,
                                createdAtMs: baseNow,
                                expiresAtMs: baseNow + 86_400_000,
                                revoked: false
                            )
                        ]
                    )
                )

                // Role change before saveSpace: viewer -> member
                let promoted = try lcAccess.changeMemberRole(
                    spaceId: boardSpaceId,
                    actorDeviceId: s77.organizerDeviceId,
                    targetDeviceId: s77.permanentMemberDeviceId,
                    newRole: .member,
                    nowMs: baseNow + 10
                )
                check(promoted.role == .member, "organizer promoted permanent peer from viewer to member")

                let savedDoc = try lcAccess.saveSpace(
                    spaceId: boardSpaceId,
                    actorDeviceId: s77.organizerDeviceId,
                    nowMs: baseNow + 20
                )
                check(
                    savedDoc.space.mode == s77.expectedMode
                        && savedDoc.space.expiresAtMs == s77.expectedExpiresAtMs
                        && savedDoc.space.accessGeneration == s77.expectedAccessGeneration
                        && savedDoc.invites.allSatisfy(\.revoked),
                    "saveSpace converts board -> folder, clears expiry, rotates accessGeneration, and revokes temp invites"
                )
                let permAfter = savedDoc.members.first { $0.deviceId == s77.permanentMemberDeviceId }
                let guestAfter = savedDoc.members.first { $0.deviceId == s77.temporaryGuestDeviceId }
                let pendAfter = savedDoc.members.first { $0.deviceId == s77.pendingGuestDeviceId }
                check(
                    permAfter?.status == s77.expectedPermanentMemberStatus
                        && permAfter?.accessGeneration == s77.expectedAccessGeneration
                        && guestAfter?.status == s77.expectedTemporaryGuestStatus
                        && pendAfter?.status == s77.expectedPendingGuestStatus,
                    "saveSpace preserves permanent member at new generation and revokes temp/pending guests"
                )

                let paused = try lcAccess.setPaused(true, spaceId: boardSpaceId,
                    actorDeviceId: s77.organizerDeviceId, nowMs: baseNow + 21)
                check(paused.space.state == .paused && paused.space.accessGeneration == savedDoc.space.accessGeneration + 1,
                      "pause invalidates outstanding grants")
                let denied = try? lcAccess.authorizedSnapshot(spaceId: boardSpaceId,
                    requesterDeviceId: s77.permanentMemberDeviceId, nowMs: baseNow + 22)
                check(denied == nil, "paused catalog unavailable")
                let unauthorized = try? lcAccess.setPaused(false, spaceId: boardSpaceId,
                    actorDeviceId: s77.permanentMemberDeviceId, nowMs: baseNow + 23)
                check(unauthorized == nil, "member cannot reopen")
                let reopened = try lcAccess.setPaused(false, spaceId: boardSpaceId,
                    actorDeviceId: s77.organizerDeviceId, nowMs: baseNow + 24)
                let afterResume = try lcAccess.authorizedSnapshot(spaceId: boardSpaceId,
                    requesterDeviceId: s77.permanentMemberDeviceId, nowMs: baseNow + 25)
                check(reopened.space.state == .active && afterResume.space.spaceId == boardSpaceId,
                      "reopen preserves trusted member and ID")
                let again = try lcAccess.saveSpace(spaceId: boardSpaceId, actorDeviceId: s77.organizerDeviceId,
                                                   nowMs: baseNow + 26)
                check(again == reopened, "saving a persistent space preserves access and grants")

                // Permanent member leaves cleanly
                try lcAccess.leaveSpace(
                    spaceId: boardSpaceId,
                    actorDeviceId: s77.permanentMemberDeviceId,
                    nowMs: baseNow + 30
                )
                let docAfterLeave = try lcStore.loadSpaceDocument(spaceId: boardSpaceId)!
                check(
                    docAfterLeave.members.first { $0.deviceId == s77.permanentMemberDeviceId }?.status == .left,
                    "leaveSpace marks non-organizer member .left cleanly"
                )

                // Close for All preserves user original files on disk and blocks reopening via tombstone
                let origDir = accessDir.appendingPathComponent("originals-untouched", isDirectory: true)
                try FileManager.default.createDirectory(at: origDir, withIntermediateDirectories: true)
                let origFile = origDir.appendingPathComponent("stem-master.wav")
                try Data(lifecycle.closeSpaceScenario.preserveOriginalBytesUtf8.utf8).write(to: origFile)
                let closeMgrKeyStore = InMemorySharedSpaceKeyStore()
                let closeMgr = SharedSpacesManager(storeDirectoryURL: lcDir, keyStore: closeMgrKeyStore)
                let createdClose = try closeMgr.createSpace(
                    title: "Project To Close",
                    mode: .folder,
                    organizerDisplayName: "Org",
                    nowMs: baseNow + 40
                )
                let closeId = createdClose.document.space.spaceId
                _ = try closeMgr.publishLocalURLs(spaceId: closeId, urls: [origFile], nowMs: baseNow + 45)
                let tomb = try closeMgr.closeSpaceForAll(
                    spaceId: closeId,
                    reason: lifecycle.closeSpaceScenario.reason,
                    nowMs: baseNow + 50
                )
                let closedFlag = try lcStore.isClosedSpace(spaceId: closeId)
                let docAfterClose = try lcStore.loadSpaceDocument(spaceId: closeId)
                let bindingsAfterClose = try lcStore.loadLocalBindings(spaceId: closeId)
                check(
                    tomb.spaceId == closeId
                        && closedFlag
                        && docAfterClose == nil
                        && bindingsAfterClose.isEmpty,
                    "closeSpaceForAll records tombstone and removes catalog document and local bindings"
                )
                let preservedBytes = try String(contentsOf: origFile, encoding: .utf8)
                check(
                    preservedBytes == lifecycle.closeSpaceScenario.preserveOriginalBytesUtf8,
                    "closeSpaceForAll leaves original user file on disk completely untouched"
                )
            } catch {
                check(false, "SharedSpacesManager lifecycle test threw unexpected error: \(error)")
            }
        }

        if failures > 0 {
            exit(1)
        }
    }

    private final class MockZoneTransport: SpaceCursorTransport, @unchecked Sendable {
        let cursorPipe = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var cursorMessages: AsyncStream<Data> { cursorPipe.stream }
        var cursorOpen: Bool { isOpen }
        private var cursorFrames: [Data] = []
        func enableCursorChannel(initiator: Bool) throws {}
        func sendCursor(_ data: Data) -> Bool {
            lock.withLock { cursorFrames.append(data) }
            return true
        }
        func cursors() -> [Data] { lock.withLock { cursorFrames } }
        let events: AsyncStream<P2PTransportEvent>
        private let lock = NSLock()
        private(set) var open = true
        private(set) var closed = false
        var failNextSend = false
        var sentFrames: [Data] = []
        var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open && !closed }
        var bufferedAmount: Int { 0 }
        var negotiatedMaxMessageSize = 16384
        var localSDP: String? { nil }
        var remoteSDP: String? { nil }
        init() {
            var cont: AsyncStream<P2PTransportEvent>.Continuation!
            self.events = AsyncStream { cont = $0 }
            cont.finish()
        }
        func startOffer(channelLabel: String) throws {}
        func setRemoteDescription(sdp: String, type: String) throws {}
        func addRemoteCandidate(candidate: String, sdpMid: String?) throws {}
        func send(_ data: Data) throws {
            lock.lock()
            defer { lock.unlock() }
            if failNextSend {
                failNextSend = false
                throw SharedSpaceHostSession.Failure.invalidMessage
            }
            guard open && !closed else { throw SharedSpaceHostSession.Failure.invalidMessage }
            sentFrames.append(data)
        }
        func setBufferedAmountLowThreshold(_ bytes: Int) {}
        func waitForDrain(timeoutSeconds: TimeInterval) async {}
        func close() { lock.lock(); closed = true; open = false; lock.unlock() }
        func snapshot() -> [Data] { lock.lock(); defer { lock.unlock() }; return sentFrames }
        func clear() { lock.lock(); sentFrames.removeAll(); lock.unlock() }
    }

    private static func runJSZoneBuilder(request: [String: Any]) throws -> [String: Any] {
        let scriptPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Server/signaling/public/assets/space-join.js").path
        let js = """
        import { buildSpaceJoin, buildSpaceZoneCommand } from \(String(reflecting: "file://\(scriptPath)"));
        const input = JSON.parse(await new Promise(resolve => {
          let s = ''; process.stdin.setEncoding('utf8');
          process.stdin.on('data', d => s += d); process.stdin.on('end', () => resolve(s));
        }));
        const join = await buildSpaceJoin({
          spaceId: input.spaceId, inviteId: 'inv-swift-test',
          secretB64: Buffer.alloc(32, 0x33).toString('base64url'),
          nonce: 'nonce-swift-test', displayName: 'SwiftMember', pin: '0429',
        });
        const outputs = [];
        for (const entry of input.commands) {
          const { id, frame } = await buildSpaceZoneCommand(join, 'member', entry.catalog, entry.command);
          const envelope = JSON.parse(new TextDecoder().decode(frame));
          outputs.push({ id, frameLength: frame.byteLength, envelope });
        }
        process.stdout.write(JSON.stringify({ deviceId: join.deviceId, publicKeyB64: join.publicKeyB64, outputs }));
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["node", "--input-type=module", "-e", js]
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        inPipe.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: request))
        try inPipe.fileHandleForWriting.close()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "VerifyStage7Spaces", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "node failed: \(String(decoding: errData, as: UTF8.self))"])
        }
        return try JSONSerialization.jsonObject(with: outData) as! [String: Any]
    }

    @MainActor
    private static func verifyGuestZoneHost(check: @MainActor (Bool, String) -> Void) async throws {
        let baseNow: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dd-zone-host-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // 1. Decode and apply all 10 fixtures/stage7/zone-command-vectors.json using real JS builder (zero re-signing).
        let fixtureURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures/stage7/zone-command-vectors.json")
        let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [String: Any]
        let catalog = fixture["catalog"] as! [String: Any]
        let vecSpaceId = catalog["space_id"] as! String
        let vectors = fixture["vectors"] as! [[String: Any]]
        let jsCommands = vectors.map { ["catalog": catalog, "command": $0["command"]!] }
        let jsOut = try runJSZoneBuilder(request: ["spaceId": vecSpaceId, "commands": jsCommands])
        let jsPeerId = jsOut["deviceId"] as! String
        let jsPeerKey = jsOut["publicKeyB64"] as! String
        let outputs = jsOut["outputs"] as! [[String: Any]]

        for (index, vector) in vectors.enumerated() {
            let name = vector["name"] as! String
            let out = outputs[index]
            let envelope = out["envelope"] as! [String: Any]
            let opJson = envelope["operation"] as! String
            let op = try JSONDecoder().decode(SpaceOperation.self, from: Data(opJson.utf8))
            let vecDir = root.appendingPathComponent("vec-\(index)")
            let store = try SharedSpaceStore(directoryURL: vecDir)
            let access = SharedSpaceAccessController(store: store)
            let owner = SharedSpaceDeviceIdentity()
            let created = try access.createSpace(title: "Vectors", mode: .board, organizerIdentity: owner,
                                                 organizerDisplayName: "Owner", nowMs: baseNow)
            var doc = try created.document.migratedToCanvas()
            doc.space = SharedSpace(
                spaceId: vecSpaceId,
                title: "Vectors",
                organizerDeviceId: owner.deviceId,
                mode: .board,
                preferredView: .board,
                state: .active,
                createdAtMs: baseNow,
                catalogRevision: 9_007_199_254_740_993,
                accessGeneration: 7
            )
            doc.members[0].accessGeneration = 7
            doc.canvas?.zones = [
                SpaceCanvasZone(zoneId: "zone-alpha", title: "Монтаж 🎞", authorDeviceId: jsPeerId, revision: 3,
                                boardPosition: .init(x: -100.25, y: 40.5, width: 580, height: 290, zIndex: 1)),
                SpaceCanvasZone(zoneId: "zone-beta", title: "Color & Sound", authorDeviceId: jsPeerId,
                                revision: 9_007_199_254_740_993,
                                boardPosition: .init(x: 600.125, y: -120.75, width: 420.5, height: 310.25, zIndex: 2)),
            ]
            doc.items = [
                SpaceItem(itemId: "note-unzoned", spaceId: vecSpaceId, kind: .note, authorDeviceId: owner.deviceId,
                          title: "Loose Card", noteText: "Outside zones",
                          boardPosition: .init(x: 12.5, y: -30.25, width: 220, height: 120, zIndex: 3),
                          zoneId: nil, revision: 4, createdAtMs: baseNow, updatedAtMs: baseNow, deleted: false),
                SpaceItem(itemId: "note-in-alpha", spaceId: vecSpaceId, kind: .note, authorDeviceId: owner.deviceId,
                          title: "Grouped Card", noteText: "Inside alpha",
                          boardPosition: .init(x: 120.75, y: -10.25, width: 200, height: 100, zIndex: 4),
                          zoneId: "zone-alpha", revision: 9_007_199_254_740_995,
                          createdAtMs: baseNow, updatedAtMs: baseNow, deleted: false),
            ]
            doc.members.append(SpaceDeviceMember(
                deviceId: jsPeerId, publicKeyB64: jsPeerKey, displayName: "Guest", deviceLabel: nil,
                role: .member, status: .approved, isTemporaryGuest: false,
                joinedAtMs: baseNow, lastSeenAtMs: baseNow, accessGeneration: 7))
            try store.saveSpaceDocument(doc)
            let res = try access.applyGuestZoneCommand(spaceId: vecSpaceId, organizerDeviceId: owner.deviceId,
                                                       deviceId: jsPeerId, publicKeyB64: jsPeerKey,
                                                       operation: op, nowMs: baseNow + 10)
            check(res == .applied(revision: 9_007_199_254_740_994),
                  "JS->Swift vector \(name) decodes and applies without re-signing")
        }

        // 1b. Stateful 8-command sequence generated by real JS buildSpaceZoneCommand (zero re-signing).
        do {
            let seqDir = root.appendingPathComponent("seq")
            let seqStore = try SharedSpaceStore(directoryURL: seqDir)
            let seqAccess = SharedSpaceAccessController(store: seqStore)
            let seqOwner = SharedSpaceDeviceIdentity()
            let seqCreated = try seqAccess.createSpace(title: "SeqZones", mode: .board, organizerIdentity: seqOwner,
                                                       organizerDisplayName: "Owner", nowMs: baseNow)
            let seqSid = seqCreated.document.space.spaceId
            var seqDoc = try seqCreated.document.migratedToCanvas()
            seqDoc.space.catalogRevision = 9_007_199_254_740_993
            seqDoc.items.append(SpaceItem(
                itemId: "card-1", spaceId: seqSid, kind: .note, authorDeviceId: seqOwner.deviceId,
                parentFolderId: "folder-orig", title: "Host Card", noteText: "Owned by host",
                boardPosition: .init(x: 50.25, y: -10.5, width: 220, height: 120, zIndex: 2),
                zoneId: nil, revision: 1, createdAtMs: baseNow, updatedAtMs: baseNow, deleted: false))
            try seqStore.saveSpaceDocument(seqDoc)

            func catalogV2(_ d: SharedSpaceDocument) -> [String: Any] {
                let zs: [[String: Any]] = (d.canvas?.zones ?? []).map { z in
                    ["zone_id": z.zoneId, "title": z.title, "revision": String(z.revision),
                     "board_x": z.boardPosition.x, "board_y": z.boardPosition.y,
                     "board_width": z.boardPosition.width, "board_height": z.boardPosition.height,
                     "board_z_index": z.boardPosition.zIndex]
                }
                let its: [[String: Any]] = d.items.filter { !$0.deleted }.compactMap { i in
                    guard let p = d.worldPosition(for: i) else { return nil }
                    var row: [String: Any] = ["item_id": i.itemId, "author_device_id": i.authorDeviceId,
                        "kind": "note", "title": i.title, "item_revision": String(i.revision),
                        "access_generation": String(d.space.accessGeneration),
                        "board_x": p.x, "board_y": p.y, "board_width": p.width,
                        "board_height": p.height, "board_z_index": p.zIndex]
                    if let zid = i.zoneId { row["zone_id"] = zid }
                    return row
                }
                return ["catalog_version": 2, "space_id": d.space.spaceId,
                        "revision": String(d.space.catalogRevision),
                        "access_generation": String(d.space.accessGeneration),
                        "space": ["title": d.space.title, "preferred_view": "board"],
                        "zones": zs, "items": its]
            }

            let scriptPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Server/signaling/public/assets/space-join.js").path
            let jsSeq = """
            import readline from 'node:readline';
            import { buildSpaceJoin, buildSpaceZoneCommand } from \(String(reflecting: "file://\(scriptPath)"));
            const join = await buildSpaceJoin({
              spaceId: process.argv[1], inviteId: 'inv-seq',
              secretB64: Buffer.alloc(32, 7).toString('base64url'),
              nonce: 'n-seq', displayName: 'SeqMember', pin: '1234',
            });
            process.stdout.write(JSON.stringify({ deviceId: join.deviceId, publicKeyB64: join.publicKeyB64 }) + '\\n');
            const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
            for await (const line of rl) {
              if (!line.trim()) continue;
              const req = JSON.parse(line);
              const { id, frame } = await buildSpaceZoneCommand(join, 'member', req.catalog, req.command);
              process.stdout.write(JSON.stringify({ id, frameLength: frame.byteLength, envelope: JSON.parse(new TextDecoder().decode(frame)) }) + '\\n');
            }
            """
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["node", "--input-type=module", "-e", jsSeq, seqSid]
            let inPipe = Pipe(), outPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.standardError
            try proc.run()
            var outBuf = Data()
            func readLineJSON() throws -> [String: Any] {
                while true {
                    if let nl = outBuf.firstIndex(of: 0x0a) {
                        let lineData = outBuf.prefix(upTo: nl)
                        outBuf.removeSubrange(...nl)
                        return try JSONSerialization.jsonObject(with: Data(lineData)) as! [String: Any]
                    }
                    let chunk = outPipe.fileHandleForReading.availableData
                    if chunk.isEmpty { throw SharedSpaceHostSession.Failure.invalidMessage }
                    outBuf.append(chunk)
                }
            }
            let hello = try readLineJSON()
            let gid = hello["deviceId"] as! String
            let gkey = hello["publicKeyB64"] as! String
            _ = try seqAccess.submitJoinRequest(spaceId: seqSid, inviteId: seqCreated.inviteLink.inviteId,
                providedSecretHashHex: seqCreated.inviteLink.inviteSecretHashHex, deviceId: gid,
                publicKeyB64: gkey, displayName: "SeqMember", isTemporaryGuest: false, nowMs: baseNow + 1)
            try seqAccess.admitPendingMember(spaceId: seqSid, actorDeviceId: seqOwner.deviceId,
                                             targetDeviceId: gid, assignedRole: .member, nowMs: baseNow + 1)
            let steps: [[String: Any]] = [
                ["action": "create_zone", "zone_id": "z-a", "title": "Alpha",
                 "board_position": ["x": 10, "y": 20, "width": 400, "height": 300, "z_index": 0]],
                ["action": "create_zone", "zone_id": "z-b", "title": "Beta",
                 "board_position": ["x": 500, "y": 20, "width": 400, "height": 300, "z_index": 1]],
                ["action": "rename_zone", "zone_id": "z-a", "title": "Alpha \"Renamed\""],
                ["action": "move_zone", "zone_id": "z-a", "world_origin": ["x": -100.25, "y": 40.5]],
                ["action": "put_item_in_zone", "item_id": "card-1", "target_zone_id": "z-a"],
                ["action": "move_canvas_item", "item_id": "card-1", "target_world_origin": ["x": 60.5, "y": 70.25]],
                ["action": "transfer_item_zone", "item_id": "card-1", "source_zone_id": "z-a", "target_zone_id": "z-b"],
                ["action": "extract_item_from_zone", "item_id": "card-1", "source_zone_id": "z-b"],
                ["action": "move_canvas_item", "item_id": "card-1", "target_world_origin": ["x": 12.25, "y": -5.5]],
                ["action": "dissolve_zone", "zone_id": "z-a"],
            ]
            var expectedRev = try seqStore.loadSpaceDocument(spaceId: seqSid)!.space.catalogRevision
            for step in steps {
                let cur = try seqStore.loadSpaceDocument(spaceId: seqSid)!
                var reqData = try JSONSerialization.data(withJSONObject: ["catalog": catalogV2(cur), "command": step])
                reqData.append(0x0a)
                inPipe.fileHandleForWriting.write(reqData)
                let out = try readLineJSON()
                let env = out["envelope"] as! [String: Any]
                let opJson = env["operation"] as! String
                let op = try JSONDecoder().decode(SpaceOperation.self, from: Data(opJson.utf8))
                let res = try seqAccess.applyGuestZoneCommand(spaceId: seqSid, organizerDeviceId: seqOwner.deviceId,
                                                              deviceId: gid, publicKeyB64: gkey,
                                                              operation: op, nowMs: baseNow + 20)
                expectedRev += 1
                check(res == .applied(revision: expectedRev), "JS->Swift stateful step \(step["action"]!) applied at rev \(expectedRev)")
            }
            try inPipe.fileHandleForWriting.close()
            proc.waitUntilExit()
            let finalDoc = try seqStore.loadSpaceDocument(spaceId: seqSid)!
            let card = finalDoc.items.first { $0.itemId == "card-1" }!
            check(proc.terminationStatus == 0
                  && card.authorDeviceId == seqOwner.deviceId
                  && card.parentFolderId == "folder-orig"
                  && card.zoneId == nil
                  && card.boardPosition?.x == 12.25
                  && card.boardPosition?.y == -5.5
                  && finalDoc.canvasZone("z-a") == nil
                  && finalDoc.canvasZone("z-b") != nil,
                  "JS->Swift stateful 8-command sequence preserves owner, folder, and world position")
        }

        // 2. Security, conflict, retry, lifecycle & host channel tests.
        let secDir = root.appendingPathComponent("sec")
        let store = try SharedSpaceStore(directoryURL: secDir)
        let access = SharedSpaceAccessController(store: store)
        let sync = SharedSpaceSyncEngine(store: store, access: access)
        let owner = SharedSpaceDeviceIdentity()
        let m1 = SharedSpaceDeviceIdentity()
        let m2 = SharedSpaceDeviceIdentity()
        let viewer = SharedSpaceDeviceIdentity()
        let created = try access.createSpace(title: "HostSec", mode: .board, organizerIdentity: owner,
                                             organizerDisplayName: "Owner", lifetimeSeconds: 86_400, nowMs: baseNow)
        let sid = created.document.space.spaceId
        let inv = created.inviteLink
        func admit(_ peer: SharedSpaceDeviceIdentity, role: SpaceRole) throws {
            _ = try access.submitJoinRequest(spaceId: sid, inviteId: inv.inviteId,
                                             providedSecretHashHex: inv.inviteSecretHashHex,
                                             deviceId: peer.deviceId, publicKeyB64: peer.publicKeyB64,
                                             displayName: "Peer", isTemporaryGuest: false, nowMs: baseNow)
            try access.admitPendingMember(spaceId: sid, actorDeviceId: owner.deviceId,
                                          targetDeviceId: peer.deviceId, assignedRole: role, nowMs: baseNow)
        }
        try admit(m1, role: .member)
        try admit(m2, role: .member)
        try admit(viewer, role: .viewer)
        var doc = try store.loadSpaceDocument(spaceId: sid)!
        doc = try doc.migratedToCanvas()
        doc.space.catalogRevision = 9_007_199_254_740_993
        try store.saveSpaceDocument(doc)
        let gen = doc.space.accessGeneration
        _ = try sync.applyZoneCommand(spaceId: sid, actor: owner, command: SpaceZoneCommand(
            opId: "op-org-z", spaceId: sid, accessGeneration: gen, createdAtMs: baseNow + 1,
            kind: .createZone(zoneId: "org-zone", title: "Owner Zone", boardPosition: .grid(at: 0))),
            nowMs: baseNow + 1)

        func sign(_ actor: SharedSpaceDeviceIdentity, id: String, kind: SpaceZoneCommandKind, gen overrideGen: UInt64? = nil) throws -> SpaceOperation {
            try SharedSpaceSyncEngine.signZoneCommand(identity: actor, command: SpaceZoneCommand(
                opId: id, spaceId: sid, accessGeneration: overrideGen ?? gen, createdAtMs: baseNow + 5, kind: kind))
        }
        func applyZone(_ peer: SharedSpaceDeviceIdentity, key: String? = nil, op: SpaceOperation, now: Int64? = nil) throws -> SharedSpaceAccessController.GuestZoneCommandResult {
            try access.applyGuestZoneCommand(spaceId: sid, organizerDeviceId: owner.deviceId,
                                             deviceId: peer.deviceId, publicKeyB64: key ?? peer.publicKeyB64,
                                             operation: op, nowMs: now ?? baseNow + 10)
        }
        let before = try store.loadSpaceDocument(spaceId: sid)!
        // Foreign rename/dissolve and viewer -> denied.
        let hijRename = try sign(m1, id: "op-hr", kind: .renameZone(zoneId: "org-zone", baseZoneRevision: 1, title: "No"))
        let hijDissolve = try sign(m1, id: "op-hd", kind: .dissolveZone(zoneId: "org-zone", baseZoneRevision: 1))
        let viewerMove = try sign(viewer, id: "op-vm", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 1, worldOrigin: .init(x: 1, y: 2)))
        check(try applyZone(m1, op: hijRename) == .denied, "foreign rename_zone denied")
        check(try applyZone(m1, op: hijDissolve) == .denied, "foreign dissolve_zone denied")
        check(try applyZone(viewer, op: viewerMove) == .denied, "viewer zone command denied")
        // Wrong key, organizer impersonation, bad op_id -> throw.
        let validMove = try sign(m1, id: "op-m1-mv", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 1, worldOrigin: .init(x: 40, y: 50)))
        check((try? applyZone(m1, key: m2.publicKeyB64, op: validMove)) == nil, "wrong pinned key throws")
        check((try? applyZone(owner, op: validMove)) == nil, "organizer impersonation throws")
        let badIdOp = SpaceOperation(opId: "bad|id", spaceId: sid, authorDeviceId: m1.deviceId,
                                     baseItemRevision: 1, action: .moveZone, targetItemId: nil,
                                     accessGeneration: gen, createdAtMs: baseNow + 5,
                                     payloadJson: validMove.payloadJson, signatureB64: validMove.signatureB64)
        check((try? applyZone(m1, op: badIdOp)) == nil, "invalid op_id throws")
        // Forged author, sequence, non-zone action, cross-space, stale op gen -> denied.
        let withSeq = try m1.signOperation(SpaceOperation(
            opId: "op-seq", spaceId: sid, sequence: 7, authorDeviceId: m1.deviceId,
            baseItemRevision: 1, action: .moveZone, targetItemId: nil,
            accessGeneration: gen, createdAtMs: baseNow + 5, payloadJson: validMove.payloadJson, signatureB64: ""))
        let deleteOp = try m1.signOperation(SpaceOperation(
            opId: "op-del", spaceId: sid, sequence: nil, authorDeviceId: m1.deviceId,
            baseItemRevision: 1, action: .deleteItem, targetItemId: "org-zone",
            accessGeneration: gen, createdAtMs: baseNow + 5, payloadJson: "{}", signatureB64: ""))
        let wrongSpace = try m1.signOperation(SpaceOperation(
            opId: "op-xs", spaceId: "other-space", sequence: nil, authorDeviceId: m1.deviceId,
            baseItemRevision: 1, action: .moveZone, targetItemId: nil,
            accessGeneration: gen, createdAtMs: baseNow + 5, payloadJson: validMove.payloadJson, signatureB64: ""))
        let staleGen = try sign(m1, id: "op-sg", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 1, worldOrigin: .init(x: 1, y: 1)), gen: gen - 1)
        let forgedAuthor = try m2.signOperation(SpaceOperation(
            opId: "op-fa", spaceId: sid, sequence: nil, authorDeviceId: m2.deviceId,
            baseItemRevision: 1, action: .moveZone, targetItemId: nil,
            accessGeneration: gen, createdAtMs: baseNow + 5, payloadJson: validMove.payloadJson, signatureB64: ""))
        for (label, op) in [("sequence", withSeq), ("non-zone", deleteOp), ("cross-space", wrongSpace),
                            ("stale-gen", staleGen), ("forged-author", forgedAuthor)] {
            check(try applyZone(m1, op: op) == .denied, "\(label) denied")
        }
        check(try store.loadSpaceDocument(spaceId: sid)! == before, "all rejections leave document unchanged")

        // 3. SharedSpaceHostSession handler: v1 rejection, ordering, 2 readers, no duplicate notify, sender error, replaced nonce, revoke.
        #if DEBUG
        let host = SharedSpaceHostSession.makeForTesting(invite: inv, organizer: owner.deviceId, access: access)
        let t1 = MockZoneTransport(), t2 = MockZoneTransport(), tv1 = MockZoneTransport(), tOld = MockZoneTransport()
        let notifyBox = MockNotifyCounter()
        await host.setTestNotify { notifyBox.increment() }
        await host.attachTestChannel(id: m1.deviceId, nonce: "n1", transport: t1, verified: true, verifiedKey: m1.publicKeyB64, catalogVersion: 2)
        await host.attachTestChannel(id: m2.deviceId, nonce: "n2", transport: t2, verified: true, verifiedKey: m2.publicKeyB64, catalogVersion: 2)
        await host.attachTestChannel(id: viewer.deviceId, nonce: "nv1", transport: tv1, verified: true, verifiedKey: viewer.publicKeyB64, catalogVersion: 1)

        func encodeFrame(_ obj: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: obj) }
        let syncV2 = try encodeFrame(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2])
        check(await host.deliverTestEvent(.dataChannelMessage(syncV2), id: m1.deviceId, nonce: "n1"), "m1 v2 sync ok")
        check(await host.deliverTestEvent(.dataChannelMessage(syncV2), id: m2.deviceId, nonce: "n2"), "m2 v2 sync ok")
        t1.clear(); t2.clear()

        let sample = try encodeFrame(["type": "SPACE_CURSOR", "v": 1, "seq": 1, "x": 42, "y": -3])
        t1.cursorPipe.continuation.yield(sample)
        for _ in 0..<100 where t2.cursors().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let cursor = t2.cursors().first.flatMap { SpaceCursor.Frame.decode($0, fromHost: true) }
        check(cursor?.identity?.peerID == m1.deviceId && cursor?.point?.x == 42,
              "cursor relay supplies verified peer identity")
        check(t1.cursors().isEmpty && tv1.cursors().isEmpty && t1.snapshot().isEmpty && t2.snapshot().isEmpty,
              "cursor skips sender, uninitialized reader and reliable channels")
        t1.cursorPipe.continuation.finish()
        for _ in 0..<100 where t2.cursors().count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        check(t2.cursors().count == 2 && t1.isOpen, "cursor disconnect hides peer and keeps catalog open")

        let opEnc = String(decoding: try JSONEncoder().encode(validMove), as: UTF8.self)
        let cmdFrame = try encodeFrame(["type": "SPACE_ZONE_COMMAND", "operation": opEnc])
        // v1 channel closes on SPACE_ZONE_COMMAND.
        check(!(await host.deliverTestEvent(.dataChannelMessage(cmdFrame), id: viewer.deviceId, nonce: "nv1")),
              "v1 channel rejects SPACE_ZONE_COMMAND and closes")
        // Replaced nonce gets no reply.
        await host.attachTestChannel(id: m1.deviceId, nonce: "n1-old", transport: tOld, verified: true, verifiedKey: m1.publicKeyB64, catalogVersion: 2)
        await host.attachTestChannel(id: m1.deviceId, nonce: "n1", transport: t1, verified: true, verifiedKey: m1.publicKeyB64, catalogVersion: 2)
        check(await host.deliverTestEvent(.dataChannelMessage(syncV2), id: m1.deviceId, nonce: "n1"), "m1 resync ok")
        t1.clear()
        check(!(await host.deliverTestEvent(.dataChannelMessage(cmdFrame), id: m1.deviceId, nonce: "n1-old")),
              "replaced nonce ignored")
        check(tOld.snapshot().isEmpty, "replaced channel receives no reply")

        // Apply validMove through host channel: result strictly before single SPACE_CATALOG_CHANGED zone_delta v1.
        check(await host.deliverTestEvent(.dataChannelMessage(cmdFrame), id: m1.deviceId, nonce: "n1"), "host applies zone command")
        let revAfter = before.space.catalogRevision + 1
        let m1Msgs = t1.snapshot().map { try! JSONSerialization.jsonObject(with: $0) as! [String: Any] }
        let m2Msgs = t2.snapshot().map { try! JSONSerialization.jsonObject(with: $0) as! [String: Any] }
        check(m1Msgs.count == 2
              && m1Msgs[0]["type"] as? String == "SPACE_ZONE_RESULT"
              && m1Msgs[0]["status"] as? String == "applied"
              && m1Msgs[0]["revision"] as? String == String(revAfter)
              && m1Msgs[1]["type"] as? String == "SPACE_CATALOG_CHANGED"
              && m1Msgs[1]["replacement"] == nil
              && m1Msgs[1]["base"] as? String == String(before.space.catalogRevision)
              && m1Msgs[1]["revision"] as? String == String(revAfter)
              && (m1Msgs[1]["zone_delta"] as? [String: Any])?["kind"] as? String == "move_zone"
              && (m1Msgs[1]["zone_delta"] as? [String: Any])?["zone_id"] as? String == "org-zone",
              "author gets SPACE_ZONE_RESULT strictly before zone_delta SPACE_CATALOG_CHANGED")
        check(m2Msgs.count == 1
              && m2Msgs[0]["type"] as? String == "SPACE_CATALOG_CHANGED"
              && m2Msgs[0]["replacement"] == nil
              && m2Msgs[0]["base"] as? String == String(before.space.catalogRevision)
              && m2Msgs[0]["revision"] as? String == String(revAfter)
              && (m2Msgs[0]["zone_delta"] as? [String: Any])?["kind"] as? String == "move_zone",
              "second reader gets single zone_delta SPACE_CATALOG_CHANGED")
        // Follow-up catalogChanged(revAfter) from SharedSpacesManager.reloadFromStore must NOT duplicate.
        t1.clear(); t2.clear()
        await host.catalogChanged(revAfter)
        check(t1.snapshot().isEmpty && t2.snapshot().isEmpty, "no duplicate SPACE_CATALOG_CHANGED on reload")
        check(notifyBox.count == 1, "host notify fired once")

        // Duplicate replay returns revision and emits no change.
        check(await host.deliverTestEvent(.dataChannelMessage(cmdFrame), id: m1.deviceId, nonce: "n1"), "duplicate accepted")
        let dupMsgs = t1.snapshot().map { try! JSONSerialization.jsonObject(with: $0) as! [String: Any] }
        check(dupMsgs.count == 1 && dupMsgs[0]["status"] as? String == "duplicate"
              && dupMsgs[0]["revision"] as? String == String(revAfter) && t2.snapshot().isEmpty,
              "duplicate returns revision without broadcasting change")

        // Sender failure during reply still notifies remaining reader and host.
        t1.clear(); t2.clear()
        t1.failNextSend = true
        let secondMove = try sign(m1, id: "op-m1-mv2", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 2, worldOrigin: .init(x: 90, y: 95)))
        let secondFrame = try encodeFrame(["type": "SPACE_ZONE_COMMAND", "operation": String(decoding: try JSONEncoder().encode(secondMove), as: UTF8.self)])
        check(!(await host.deliverTestEvent(.dataChannelMessage(secondFrame), id: m1.deviceId, nonce: "n1")),
              "sender closed when reply send fails")
        let rev2 = revAfter + 1
        check(t2.snapshot().count == 1
              && (try! JSONSerialization.jsonObject(with: t2.snapshot()[0]) as! [String: Any])["revision"] as? String == String(rev2),
              "remaining reader still notified when sender disconnects during reply")
        check(notifyBox.count == 2, "host notify still fired when sender disconnected")

        // Two-member conflict returns conflict with current revision.
        t2.clear()
        let conflictOp = try sign(m2, id: "op-m2-cf", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 1, worldOrigin: .init(x: 1, y: 1)))
        let conflictFrame = try encodeFrame(["type": "SPACE_ZONE_COMMAND", "operation": String(decoding: try JSONEncoder().encode(conflictOp), as: UTF8.self)])
        check(await host.deliverTestEvent(.dataChannelMessage(conflictFrame), id: m2.deviceId, nonce: "n2"), "conflict handled")
        let cfMsg = try JSONSerialization.jsonObject(with: t2.snapshot()[0]) as! [String: Any]
        check(cfMsg["status"] as? String == "conflict" && cfMsg["revision"] as? String == String(rev2),
              "conflict reports current revision without broadcast")
        t2.clear()
        let reader = MockZoneTransport()
        await host.attachTestChannel(id: viewer.deviceId, nonce: "reader", transport: reader,
                                     verifiedKey: viewer.publicKeyB64)
        check(await host.deliverTestEvent(.dataChannelMessage(syncV2), id: viewer.deviceId, nonce: "reader"),
              "viewer subscribes before the oversized result test")
        reader.clear()
        #else
        let rev2 = before.space.catalogRevision + 2
        let secondMove = try sign(m1, id: "op-m1-mv2", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 2, worldOrigin: .init(x: 90, y: 95)))
        let conflictOp = try sign(m2, id: "op-m2-cf", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 1, worldOrigin: .init(x: 1, y: 1)))
        _ = try applyZone(m1, op: validMove)
        check(try applyZone(m1, op: validMove) == .duplicate(revision: before.space.catalogRevision + 1), "duplicate returns revision")
        _ = try applyZone(m1, op: secondMove)
        check(try applyZone(m2, op: conflictOp) == .conflict(revision: rev2), "conflict returns revision")
        #endif

        // 100 cards moved in one command.
        var bigDoc = try store.loadSpaceDocument(spaceId: sid)!
        for i in 0..<100 {
            bigDoc.items.append(SpaceItem(
                itemId: "big-\(i)", spaceId: sid, kind: .note, authorDeviceId: owner.deviceId,
                title: "Card \(i)", boardPosition: .grid(at: i), zoneId: "org-zone",
                revision: 1, createdAtMs: baseNow, updatedAtMs: baseNow, deleted: false))
        }
        try store.saveSpaceDocument(bigDoc)
        let opLogBefore = bigDoc.opLog.count
        let move100 = try sign(m2, id: "op-move-100", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 3, worldOrigin: .init(x: -40.5, y: 88.25)))
        #if DEBUG
        t2.negotiatedMaxMessageSize = 32
        let largeMoveFrame = try encodeFrame(["type": "SPACE_ZONE_COMMAND", "operation": String(decoding: try JSONEncoder().encode(move100), as: UTF8.self)])
        check(!(await host.deliverTestEvent(.dataChannelMessage(largeMoveFrame), id: m2.deviceId, nonce: "n2")),
              "sender closes when the zone result exceeds its negotiated limit")
        check(!t2.isOpen && t2.snapshot().isEmpty, "oversized result is never sent")
        let readerUpdates = reader.snapshot().map { try! JSONSerialization.jsonObject(with: $0) as! [String: Any] }
        check(reader.isOpen && readerUpdates.count == 1
              && readerUpdates[0]["type"] as? String == "SPACE_CATALOG_CHANGED"
              && readerUpdates[0]["revision"] as? String == String(rev2 + 1)
              && readerUpdates[0]["base"] as? String == String(rev2)
              && (readerUpdates[0]["zone_delta"] as? [String: Any])?["kind"] as? String == "move_zone"
              && ((readerUpdates[0]["zone_delta"] as? [String: Any])?["items"] as? [[String: Any]])?.count == 100,
              "oversized result still notifies the other reader exactly once with 100-card zone_delta")
        await host.catalogChanged(rev2 + 1)
        check(reader.snapshot().count == 1, "host reload does not repeat the oversized result notification")
        check(notifyBox.count == 3, "oversized result still refreshes the host after commit")

        // Verify host zoneMoveDelta returns nil for overflow, non-move_zone, and mismatched revision/sequence.
        let moved100Snap = try store.loadSpaceDocument(spaceId: sid)!
        check(moved100Snap.opLog.count == opLogBefore + 1
              && moved100Snap.canvasZone("org-zone")?.revision == 4
              && moved100Snap.items.first(where: { $0.itemId == "big-0" })?.revision == 1,
              "100-card move writes 1 opLog entry and keeps child revisions untouched")
        let lastSeq100 = moved100Snap.opLog.last!.sequence!
        check(SharedSpaceHostSession.zoneMoveDelta(document: moved100Snap, baseRevision: rev2, baseSequence: lastSeq100 - 1, maxBytes: 128) == nil,
              "zoneMoveDelta returns nil when frame exceeds negotiated maxBytes")
        check(SharedSpaceHostSession.zoneMoveDelta(document: moved100Snap, baseRevision: rev2 - 1, baseSequence: lastSeq100 - 1, maxBytes: 65_536) == nil,
              "zoneMoveDelta returns nil on baseRevision gap")
        check(SharedSpaceHostSession.zoneMoveDelta(document: moved100Snap, baseRevision: rev2, baseSequence: lastSeq100 - 2, maxBytes: 65_536) == nil,
              "zoneMoveDelta returns nil on baseSequence gap")
        let fullDelta100 = SharedSpaceHostSession.zoneMoveDelta(document: moved100Snap, baseRevision: rev2, baseSequence: lastSeq100 - 1, maxBytes: 65_536)
        check(fullDelta100 != nil && fullDelta100!.count < 16_384,
              "zoneMoveDelta for 100 cards is compact (< 16 KiB)")
        // Verify non-move_zone action (rename_zone) emits nil delta -> plain SPACE_CATALOG_CHANGED.
        let renameDocBefore = try store.loadSpaceDocument(spaceId: sid)!
        let renameSeqBefore = renameDocBefore.opLog.last!.sequence!
        let renameOutcome = try sync.applyZoneCommand(
            spaceId: sid, actor: owner,
            command: SpaceZoneCommand(
                opId: "op-rename-plain", spaceId: sid, accessGeneration: gen, createdAtMs: baseNow + 10,
                kind: .renameZone(zoneId: "org-zone", baseZoneRevision: 4, title: "Renamed")),
            nowMs: baseNow + 10)
        if case .applied(_, let rRev) = renameOutcome {
            check(rRev == rev2 + 2, "rename_zone applied")
        } else {
            check(false, "rename_zone applied")
        }
        let renameDocAfter = try store.loadSpaceDocument(spaceId: sid)!
        check(SharedSpaceHostSession.zoneMoveDelta(document: renameDocAfter, baseRevision: rev2 + 1, baseSequence: renameSeqBefore, maxBytes: 65_536) == nil,
              "zoneMoveDelta returns nil for rename_zone")
        reader.clear()
        await host.catalogChanged(rev2 + 2)
        let renameUpdates = try reader.snapshot().map { try JSONDecoder().decode([String: String].self, from: $0) }
        check(renameUpdates == [["type": "SPACE_CATALOG_CHANGED", "revision": String(rev2 + 2)]],
              "rename_zone broadcasts plain SPACE_CATALOG_CHANGED without zone_delta")
        // Verify sequential move_zone after a plain notification does NOT emit a broken delta (sentRevision lagged).
        let moveAfterRename = try sign(m2, id: "op-mv-after-rename", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 5, worldOrigin: .init(x: 12, y: 34)))
        check(try applyZone(m2, op: moveAfterRename) == .applied(revision: rev2 + 3), "move_zone after rename applied")
        reader.clear()
        await host.catalogChanged(rev2 + 3)
        let afterRenameUpdates = try reader.snapshot().map { try JSONDecoder().decode([String: String].self, from: $0) }
        check(afterRenameUpdates == [["type": "SPACE_CATALOG_CHANGED", "revision": String(rev2 + 3)]],
              "lagged reader after plain notification receives plain SPACE_CATALOG_CHANGED (never broken delta)")
        // Restore reader sync and verify a fresh move_zone emits zone_delta again (no permanent fallback).
        reader.clear()
        check(await host.deliverTestEvent(.dataChannelMessage(syncV2), id: viewer.deviceId, nonce: "reader"), "reader resyncs")
        // Drain remaining pages if snapshot is paginated (100 cards fit in 1-2 pages).
        let syncDocNow = try store.loadSpaceDocument(spaceId: sid)!
        var curSyncOff = (reader.snapshot().last.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })?["next"] as? Int
        while let off = curSyncOff {
            let nextReq = try encodeFrame(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2,
                                           "revision": String(syncDocNow.space.catalogRevision),
                                           "access_generation": String(syncDocNow.space.accessGeneration), "offset": off])
            reader.clear()
            check(await host.deliverTestEvent(.dataChannelMessage(nextReq), id: viewer.deviceId, nonce: "reader"), "reader next page")
            curSyncOff = (reader.snapshot().last.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })?["next"] as? Int
        }
        reader.clear()
        let moveResynced = try sign(m2, id: "op-mv-resynced", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 6, worldOrigin: .init(x: -5.5, y: 7.25)))
        check(try applyZone(m2, op: moveResynced) == .applied(revision: rev2 + 4), "move_zone after resync applied")
        await host.catalogChanged(rev2 + 4)
        let resyncedUpdates = reader.snapshot().map { try! JSONSerialization.jsonObject(with: $0) as! [String: Any] }
        check(resyncedUpdates.count == 1
              && resyncedUpdates[0]["base"] as? String == String(rev2 + 3)
              && resyncedUpdates[0]["revision"] as? String == String(rev2 + 4)
              && (resyncedUpdates[0]["zone_delta"] as? [String: Any])?["kind"] as? String == "move_zone",
              "resynced reader receives zone_delta again")
        // Verify guest apply of emitted delta matches a fresh full snapshot page-for-page.
        let freshDocAfter = try store.loadSpaceDocument(spaceId: sid)!
        let emittedZone = freshDocAfter.canvasZone("org-zone")!
        if let emittedDelta = resyncedUpdates.first?["zone_delta"] as? [String: Any] {
            check((emittedDelta["board_x"] as? NSNumber)?.doubleValue == emittedZone.boardPosition.x
                  && (emittedDelta["board_y"] as? NSNumber)?.doubleValue == emittedZone.boardPosition.y
                  && emittedDelta["zone_revision"] as? String == String(emittedZone.revision),
                  "emitted zone_delta matches persisted document exactly")
        } else {
            check(false, "fresh delta present")
        }
        // Verify zone_delta <-> replacement alternation (move_zone -> moveItem on loose card -> move_zone).
        var looseDoc = try store.loadSpaceDocument(spaceId: sid)!
        let looseCard = SpaceItem(
            itemId: "loose-alt", spaceId: sid, kind: .note, authorDeviceId: owner.deviceId,
            title: "Loose Alt", boardPosition: .init(x: 10, y: 10, width: 120, height: 80, zIndex: 1),
            revision: 1, createdAtMs: baseNow, updatedAtMs: baseNow, deleted: false)
        looseDoc.items.append(looseCard)
        looseDoc.space.catalogRevision += 1
        let looseAddSeq = (looseDoc.opLog.last?.sequence ?? 0) + 1
        looseDoc.opLog.append(try owner.signOperation(SpaceOperation(
            opId: "op-add-loose-alt", spaceId: sid, sequence: looseAddSeq,
            authorDeviceId: owner.deviceId, baseItemRevision: 0, action: .createItem,
            targetItemId: "loose-alt", accessGeneration: looseDoc.space.accessGeneration,
            createdAtMs: baseNow, payloadJson: "{}", signatureB64: "")))
        try store.saveSpaceDocument(looseDoc)
        // Resync reader to include loose-alt.
        reader.clear()
        check(await host.deliverTestEvent(.dataChannelMessage(syncV2), id: viewer.deviceId, nonce: "reader"), "reader resyncs with loose-alt")
        var altOff = (try! JSONSerialization.jsonObject(with: reader.snapshot().last!) as! [String: Any])["next"] as? Int
        while let off = altOff {
            let nextReq = try encodeFrame(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2,
                                           "revision": String(looseDoc.space.catalogRevision),
                                           "access_generation": String(looseDoc.space.accessGeneration), "offset": off])
            reader.clear()
            check(await host.deliverTestEvent(.dataChannelMessage(nextReq), id: viewer.deviceId, nonce: "reader"), "reader alt page")
            altOff = (try! JSONSerialization.jsonObject(with: reader.snapshot().last!) as! [String: Any])["next"] as? Int
        }
        // Step 1: move_zone -> zone_delta
        let altRev0 = looseDoc.space.catalogRevision
        let altMv1 = try sign(m2, id: "op-alt-mv1", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 7, worldOrigin: .init(x: 20, y: 30)))
        check(try applyZone(m2, op: altMv1) == .applied(revision: altRev0 + 1), "alt move_zone 1 applied")
        reader.clear()
        await host.catalogChanged(altRev0 + 1)
        let altMsg1 = try JSONSerialization.jsonObject(with: reader.snapshot()[0]) as! [String: Any]
        check(reader.snapshot().count == 1 && altMsg1["zone_delta"] != nil && altMsg1["replacement"] == nil,
              "alt step 1 emits zone_delta")
        // Step 2: moveItem on loose card -> replacement
        let movePayload = #"{"board_position":{"x":50,"y":60,"width":120,"height":80,"z_index":1}}"#
        let altMvItem = try m2.signOperation(SpaceOperation(
            opId: "op-alt-item", spaceId: sid, sequence: nil,
            authorDeviceId: m2.deviceId, baseItemRevision: 1, action: .moveItem,
            targetItemId: "loose-alt", accessGeneration: looseDoc.space.accessGeneration,
            createdAtMs: baseNow + 15, payloadJson: movePayload, signatureB64: ""))
        check((try access.applyGuestMove(spaceId: sid, deviceId: m2.deviceId, operation: altMvItem, nowMs: baseNow + 15)) == "applied",
              "alt loose moveItem applied")
        reader.clear()
        await host.catalogChanged(altRev0 + 2)
        let altMsg2 = try JSONSerialization.jsonObject(with: reader.snapshot()[0]) as! [String: Any]
        check(reader.snapshot().count == 1 && altMsg2["replacement"] != nil && altMsg2["zone_delta"] == nil,
              "alt step 2 emits replacement")
        // Step 3: move_zone again -> zone_delta
        let altMv2 = try sign(m2, id: "op-alt-mv2", kind: .moveZone(zoneId: "org-zone", baseZoneRevision: 8, worldOrigin: .init(x: -10, y: 15)))
        check(try applyZone(m2, op: altMv2) == .applied(revision: altRev0 + 3), "alt move_zone 2 applied")
        reader.clear()
        await host.catalogChanged(altRev0 + 3)
        let altMsg3 = try JSONSerialization.jsonObject(with: reader.snapshot()[0]) as! [String: Any]
        check(reader.snapshot().count == 1 && altMsg3["zone_delta"] != nil && altMsg3["replacement"] == nil,
              "alt step 3 emits zone_delta after replacement")
        // Duplicate call for same revision does not repeat or skip later revisions.
        reader.clear()
        await host.catalogChanged(altRev0 + 3)
        check(reader.snapshot().isEmpty, "duplicate catalogChanged suppressed cleanly")
        // Also check 0-card empty zone delta!
        let emptyZoneOp = try sign(m2, id: "op-empty-z", kind: .createZone(zoneId: "empty-z", title: "Empty", boardPosition: .init(x: 10, y: 20, width: 200, height: 150, zIndex: 1)))
        check(try applyZone(m2, op: emptyZoneOp) == .applied(revision: altRev0 + 4), "empty zone created")
        let docBeforeEmptyMv = try store.loadSpaceDocument(spaceId: sid)!
        let emptyMoveOp = try sign(m2, id: "op-empty-mv", kind: .moveZone(zoneId: "empty-z", baseZoneRevision: 1, worldOrigin: .init(x: -99.25, y: 12.5)))
        check(try applyZone(m2, op: emptyMoveOp) == .applied(revision: altRev0 + 5), "empty zone moved")
        let docAfterEmptyMv = try store.loadSpaceDocument(spaceId: sid)!
        let emptyDeltaData = SharedSpaceHostSession.zoneMoveDelta(
            document: docAfterEmptyMv, baseRevision: altRev0 + 4,
            baseSequence: docBeforeEmptyMv.opLog.last!.sequence!, maxBytes: 65_536)
        let emptyDeltaObj = emptyDeltaData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        check((emptyDeltaObj?["zone_delta"] as? [String: Any])?["items"].flatMap { $0 as? [[String: Any]] }?.isEmpty == true,
              "0-card zone move_zone emits zone_delta with empty items array")
        #else
        check(try applyZone(m2, op: move100) == .applied(revision: rev2 + 1), "100-card zone move applied")
        let moved100 = try store.loadSpaceDocument(spaceId: sid)!
        check(moved100.opLog.count == opLogBefore + 1
              && moved100.canvasZone("org-zone")?.revision == 4
              && moved100.items.first(where: { $0.itemId == "big-0" })?.revision == 1,
              "100-card move writes 1 opLog entry and keeps child revisions untouched")
        #endif

        // Pause, revoke, expired, closed -> throw.
        _ = try access.setPaused(true, spaceId: sid, actorDeviceId: owner.deviceId, nowMs: baseNow + 20)
        check((try? applyZone(m2, op: conflictOp, now: baseNow + 21)) == nil, "paused throws")
        _ = try access.setPaused(false, spaceId: sid, actorDeviceId: owner.deviceId, nowMs: baseNow + 22)
        try access.denyOrRevokeMember(spaceId: sid, actorDeviceId: owner.deviceId, targetDeviceId: m2.deviceId, nowMs: baseNow + 23)
        check((try? applyZone(m2, op: conflictOp, now: baseNow + 24)) == nil, "revoked throws")
    }

    private final class MockNotifyCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        func increment() { lock.lock(); value += 1; lock.unlock() }
    }

    private static func verifyGuestZoneClient(check: @MainActor (Bool, String) -> Void) async throws {
        func jsonData(_ obj: [String: Any]) -> Data {
            try! JSONSerialization.data(withJSONObject: obj)
        }
        let sid = "space-swift-guest"
        func v2Page(
            revision: String = "10",
            gen: String = "7",
            offset: Int = 0,
            next: Int? = nil,
            zones: [[String: Any]] = [],
            items: [[String: Any]]? = nil,
            flag: Any? = NSNull(),
            includeFlag: Bool = false
        ) -> Data {
            let defaultItems: [[String: Any]] = [[
                "item_id": "c1", "author_device_id": "host", "kind": "note", "title": "Card 1",
                "item_revision": "1", "access_generation": gen,
                "board_x": 0.0, "board_y": 0.0, "board_width": 120.0, "board_height": 80.0, "board_z_index": 1
            ]]
            var dict: [String: Any] = [
                "type": "SPACE_CATALOG_SNAPSHOT",
                "catalog_version": 2,
                "space_id": sid,
                "revision": revision,
                "access_generation": gen,
                "offset": offset,
                "space": ["title": "Zones", "preferred_view": "board"],
                "zones": zones,
                "items": items ?? defaultItems
            ]
            if let next { dict["next"] = next }
            if includeFlag, let flag { dict["zone_commands_version"] = flag }
            return jsonData(dict)
        }

        // 1. CatalogReader zone_commands_version flag matrix (including Bool true vs Int 1 trap on Darwin).
        do {
            // v1 snapshot disables zone commands.
            var r1 = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: sid)
            if case .complete(let snap) = try r1.append(jsonData([
                "type": "SPACE_CATALOG_SNAPSHOT", "revision": "1", "offset": 0,
                "space": ["title": "Legacy", "preferred_view": "board"],
                "items": [["item_id": "c1", "author_device_id": "h", "kind": "note", "title": "Old"]]
            ])) {
                await check(!snap.supportsZoneCommands, "CatalogReader v1 disables zone commands")
            } else { await check(false, "CatalogReader v1 should complete") }

            // v2 missing and invalid flag types keep reading working and disable writes.
            let invalidFlags: [(String, Any, Bool)] = [
                ("missing", NSNull(), false),
                ("string \"1\"", "1", true),
                ("bool true", true, true),
                ("int 2", 2, true),
                ("int 0", 0, true),
                ("float 1.5", 1.5, true),
                ("null", NSNull(), true),
                ("object", ["v": 1], true),
            ]
            for (label, flagVal, inc) in invalidFlags {
                var r = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: sid)
                if case .complete(let snap) = try r.append(v2Page(flag: flagVal, includeFlag: inc)) {
                    await check(!snap.supportsZoneCommands, "CatalogReader disables writes for flag \(label)")
                } else {
                    await check(false, "CatalogReader must decode page cleanly for flag \(label)")
                }
            }

            // Mixed pages ([1, missing], [missing, 1], [1, "1"], [1, true]) disable writes.
            let mixedCases: [(String, Any?, Bool, Any?, Bool)] = [
                ("1 then missing", 1, true, nil, false),
                ("missing then 1", nil, false, 1, true),
                ("1 then string", 1, true, "1", true),
                ("1 then bool true", 1, true, true, true),
                ("1 then 2", 1, true, 2, true),
            ]
            for (label, f1, i1, f2, i2) in mixedCases {
                var r = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: sid)
                guard case .request = try r.append(v2Page(next: 1, flag: f1, includeFlag: i1)) else {
                    await check(false, "expected page 1 request for \(label)"); continue
                }
                guard case .complete(let snap) = try r.append(v2Page(offset: 1, items: [], flag: f2, includeFlag: i2)) else {
                    await check(false, "expected page 2 complete for \(label)"); continue
                }
                await check(!snap.supportsZoneCommands, "CatalogReader mixed pages disable writes: \(label)")
            }

            // All pages === 1 enables writes; restart with offset 0 without flag clears it.
            var rOk = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: sid)
            guard case .request = try rOk.append(v2Page(revision: "10", next: 1, flag: 1, includeFlag: true)),
                  case .complete(let snapOk) = try rOk.append(v2Page(revision: "10", offset: 1, items: [], flag: 1, includeFlag: true))
            else { await check(false, "expected all-1 v2 snapshot"); return }
            await check(snapOk.supportsZoneCommands, "CatalogReader all-1 pages enable zone commands")

            var rRestart = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: sid)
            guard case .request = try rRestart.append(v2Page(revision: "10", next: 1, flag: 1, includeFlag: true)),
                  case .complete(let snapRestart) = try rRestart.append(v2Page(revision: "11", offset: 0, includeFlag: false))
            else { await check(false, "expected restart v2 snapshot"); return }
            await check(!snapRestart.supportsZoneCommands, "CatalogReader restart at offset 0 resets zone_commands_version")
        }

        #if DEBUG
        final class MockGuestTransport: P2PDataChannelTransport, @unchecked Sendable {
            let events: AsyncStream<P2PTransportEvent>
            private let continuation: AsyncStream<P2PTransportEvent>.Continuation
            private let lock = NSLock()
            private var open = true
            private var maxMsg = 65_536
            private var sentFrames: [Data] = []
            var onSend: ((Data) -> Void)?

            init(maxMessageSize: Int = 65_536) {
                var cont: AsyncStream<P2PTransportEvent>.Continuation!
                self.events = AsyncStream { cont = $0 }
                self.continuation = cont
                self.maxMsg = maxMessageSize
            }
            var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }
            var bufferedAmount: Int { 0 }
            var negotiatedMaxMessageSize: Int { lock.lock(); defer { lock.unlock() }; return maxMsg }
            func setMaxMessageSize(_ value: Int) { lock.lock(); maxMsg = value; lock.unlock() }
            var localSDP: String? { nil }
            var remoteSDP: String? { nil }
            var selectedRoute: P2PTransportRoute? { nil }
            func startOffer(channelLabel: String) throws {}
            func setRemoteDescription(sdp: String, type: String) throws {}
            func addRemoteCandidate(candidate: String, sdpMid: String?) throws {}
            func setBufferedAmountLowThreshold(_ bytes: Int) {}
            func waitForDrain(timeoutSeconds: TimeInterval) async {}
            func createOffer() throws {}
            func send(_ data: Data) throws {
                lock.lock()
                let isOpenNow = open
                if isOpenNow { sentFrames.append(data) }
                let handler = onSend
                lock.unlock()
                guard isOpenNow else { throw SharedSpaceGuestSession.Failure.invalidMessage }
                handler?(data)
            }
            func close() {
                lock.lock()
                let wasOpen = open
                open = false
                lock.unlock()
                if wasOpen { continuation.yield(.dataChannelClosed); continuation.finish() }
            }
            func deliver(_ data: Data) { continuation.yield(.dataChannelMessage(data)) }
            func popSent() -> [Data] {
                lock.lock(); defer { lock.unlock() }
                let copy = sentFrames; sentFrames.removeAll(); return copy
            }
        }

        // Helper to build a loopback invite link for SharedSpaceGuestSession.
        let secret = P2PCrypto.base64UrlEncode(Data(repeating: 0x33, count: 32))
        let invite = try SharedSpaceInviteLink.parse("http://127.0.0.1:8080/space/\(sid)?i=testinv#\(secret)")

        // Set up host store/access to verify real Swift guest signatures with zero re-signing.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dd-swift-guest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let store = try SharedSpaceStore(directoryURL: root)
        let access = SharedSpaceAccessController(store: store)
        let owner = SharedSpaceDeviceIdentity()
        let created = try access.createSpace(title: "GuestTest", mode: .board, organizerIdentity: owner,
                                             organizerDisplayName: "Owner", nowMs: nowMs)
        var doc = try created.document.migratedToCanvas()
        doc.space = SharedSpace(spaceId: sid, title: "GuestTest", organizerDeviceId: owner.deviceId,
                                mode: .board, preferredView: .board, state: .active,
                                createdAtMs: nowMs, catalogRevision: 9_007_199_254_740_993, accessGeneration: 7)
        doc.members[0].accessGeneration = 7
        doc.canvas?.zones = [
            SpaceCanvasZone(zoneId: "org-zone", title: "OwnerZone", authorDeviceId: owner.deviceId, revision: 1,
                            boardPosition: .init(x: 0, y: 0, width: 300, height: 200, zIndex: 0))
        ]
        doc.items = [
            SpaceItem(itemId: "note-1", spaceId: sid, kind: .note, authorDeviceId: owner.deviceId,
                      title: "Note 1", noteText: "Hello",
                      boardPosition: .init(x: 10, y: 10, width: 120, height: 80, zIndex: 1),
                      zoneId: nil, revision: 2, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false)
        ]
        try store.saveSpaceDocument(doc)

        func snapshotJSON(from doc: SharedSpaceDocument, flag: Any? = 1) -> Data {
            let zones: [[String: Any]] = (doc.canvas?.zones ?? []).map { z in
                ["zone_id": z.zoneId, "title": z.title, "revision": String(z.revision),
                 "board_x": z.boardPosition.x, "board_y": z.boardPosition.y,
                 "board_width": z.boardPosition.width, "board_height": z.boardPosition.height,
                 "board_z_index": z.boardPosition.zIndex]
            }
            let items: [[String: Any]] = doc.items.filter { !$0.deleted }.map { item in
                var d: [String: Any] = [
                    "item_id": item.itemId, "author_device_id": item.authorDeviceId,
                    "kind": item.kind.rawValue, "title": item.title,
                    "item_revision": String(item.revision), "access_generation": String(doc.space.accessGeneration),
                    "board_x": item.boardPosition!.x, "board_y": item.boardPosition!.y,
                    "board_width": item.boardPosition!.width, "board_height": item.boardPosition!.height,
                    "board_z_index": item.boardPosition!.zIndex
                ]
                if let z = item.zoneId { d["zone_id"] = z }
                return d
            }
            var page: [String: Any] = [
                "type": "SPACE_CATALOG_SNAPSHOT", "catalog_version": 2, "space_id": doc.space.spaceId,
                "revision": String(doc.space.catalogRevision), "access_generation": String(doc.space.accessGeneration),
                "offset": 0, "space": ["title": doc.space.title, "preferred_view": "board"],
                "zones": zones, "items": items
            ]
            if let flag { page["zone_commands_version"] = flag }
            return jsonData(page)
        }

        // 2. Full mock-transport member test: all 8 actions applied on host without re-signing + invalid/late/foreign ignored + duplicate + conflict + denial + replacement preservation + retry.
        do {
            let guest = try SharedSpaceGuestSession(link: invite, name: "SwiftWriter", pin: "0429")
            let transport = MockGuestTransport()
            let resultCount = MockNotifyCounter()
            let runTask = Task {
                try? await guest.runCatalogForTesting(role: .member, transport: transport) { event in
                    if case .zoneResult = event { resultCount.increment() }
                }
            }
            defer { Task { await guest.stop() }; runTask.cancel() }

            // Wait for initial SPACE_SYNC_REQUEST
            for _ in 0..<50 where transport.popSent().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            transport.deliver(snapshotJSON(from: doc, flag: 1))
            for _ in 0..<50 where !(await guest.canSendZoneCommands()) { try await Task.sleep(for: .milliseconds(5)) }
            await check(await guest.canSendZoneCommands(), "DEBUG guest enables zone commands on v2 snapshot with flag 1")

            // Single-card replacement preserves supportsZoneCommands.
            var replacedDoc = doc
            replacedDoc.space.catalogRevision += 1
            replacedDoc.items[0].revision += 1
            replacedDoc.items[0].title = "Note 1 Edited"
            transport.deliver(jsonData([
                "type": "SPACE_CATALOG_CHANGED",
                "base": String(doc.space.catalogRevision),
                "revision": String(replacedDoc.space.catalogRevision),
                "replacement": [
                    "item_id": "note-1", "author_device_id": owner.deviceId,
                    "kind": "note", "title": "Note 1 Edited",
                    "item_revision": String(replacedDoc.items[0].revision),
                    "access_generation": String(doc.space.accessGeneration),
                    "board_x": 10.0, "board_y": 10.0, "board_width": 120.0, "board_height": 80.0, "board_z_index": 1
                ]
            ]))
            try await Task.sleep(for: .milliseconds(15))
            await check(await guest.canSendZoneCommands(), "single-card replacement preserves supportsZoneCommands")
            doc = replacedDoc
            try store.saveSpaceDocument(doc)

            let actions: [(String, SharedSpaceGuestSession.ZoneCommandInput)] = [
                ("create_zone a", .createZone(zoneId: "z-a", title: "Alpha", boardPosition: .init(x: 0, y: 0, width: 300, height: 200, zIndex: 1))),
                ("create_zone b", .createZone(zoneId: "z-b", title: "Beta", boardPosition: .init(x: 400, y: 0, width: 300, height: 200, zIndex: 2))),
                ("rename_zone", .renameZone(zoneId: "z-a", title: "Alpha 2")),
                ("move_zone", .moveZone(zoneId: "z-a", worldOrigin: .init(x: -50.25, y: 25.5))),
                ("put_item_in_zone", .putItemInZone(itemId: "note-1", targetZoneId: "z-a", targetWorldOrigin: nil)),
                ("move_canvas_item in zone", .moveCanvasItem(itemId: "note-1", targetWorldOrigin: .init(x: 5, y: 6))),
                ("transfer_item_zone", .transferItemZone(itemId: "note-1", sourceZoneId: "z-a", targetZoneId: "z-b", targetWorldOrigin: nil)),
                ("extract_item_from_zone", .extractItemFromZone(itemId: "note-1", sourceZoneId: "z-b", targetWorldOrigin: nil)),
                ("move_canvas_item outside", .moveCanvasItem(itemId: "note-1", targetWorldOrigin: .init(x: 12.25, y: -5.5))),
                ("dissolve_zone", .dissolveZone(zoneId: "z-a")),
            ]

            func waitForZoneCommandFrame(_ tr: MockGuestTransport) async -> Data? {
                for _ in 0..<100 {
                    for candidate in tr.popSent() {
                        if let obj = (try? JSONSerialization.jsonObject(with: candidate)) as? [String: Any],
                           obj["type"] as? String == "SPACE_ZONE_COMMAND" {
                            return candidate
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                return nil
            }

            var lastPrepared: SharedSpaceGuestSession.PreparedZoneCommand?
            for (label, input) in actions {
                _ = transport.popSent()
                let sendTask = Task { try await guest.sendZoneCommand(input, timeoutSeconds: 2, syncFallbackSeconds: 0.02) }
                guard let frame = await waitForZoneCommandFrame(transport) else {
                    await check(false, "no frame sent for \(label)"); sendTask.cancel(); break
                }
                // Concurrent second send must fail (single-flight).
                var blocked = false
                do { _ = try await guest.sendZoneCommand(.dissolveZone(zoneId: "z-b")) } catch { blocked = true }
                await check(blocked, "single-flight blocks concurrent send during \(label)")

                let env = try JSONSerialization.jsonObject(with: frame) as! [String: String]
                let opJson = env["operation"]!
                let op = try JSONDecoder().decode(SpaceOperation.self, from: Data(opJson.utf8))
                // Ignore invalid / oversized / foreign results before sending real ACK.
                let nextRev = (try store.loadSpaceDocument(spaceId: sid)!).space.catalogRevision + 1
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": "foreign", "status": "applied", "revision": String(nextRev)]))
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": op.opId, "status": "applied"]))
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": op.opId, "status": "denied", "revision": String(nextRev)]))
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": op.opId, "status": "applied", "revision": String(nextRev), "pad": String(repeating: "x", count: 520)]))
                // Simulate host applied + SPACE_CATALOG_CHANGED + snapshot.
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": op.opId, "status": "applied", "revision": String(nextRev)]))
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": op.opId, "status": "denied"]))
                // Update in-test doc using host state model via fake ACK revision bump + snapshot delivery
                var d = try store.loadSpaceDocument(spaceId: sid)!
                d.space.catalogRevision = nextRev
                switch input {
                case .createZone(let zid, let t, let p):
                    d.canvas?.zones.append(SpaceCanvasZone(zoneId: zid, title: t, authorDeviceId: op.authorDeviceId, revision: 1, boardPosition: p))
                case .renameZone(let zid, let t):
                    if let idx = d.canvas?.zones.firstIndex(where: { $0.zoneId == zid }) {
                        d.canvas!.zones[idx].title = t; d.canvas!.zones[idx].revision += 1
                    }
                case .moveZone(let zid, let o):
                    if let idx = d.canvas?.zones.firstIndex(where: { $0.zoneId == zid }) {
                        let old = d.canvas!.zones[idx].boardPosition
                        d.canvas!.zones[idx].boardPosition = SpaceBoardPosition(x: o.x, y: o.y, width: old.width, height: old.height, zIndex: old.zIndex)
                        d.canvas!.zones[idx].revision += 1
                    }
                case .putItemInZone(let iid, let tz, _):
                    if let idx = d.items.firstIndex(where: { $0.itemId == iid }) {
                        d.items[idx].zoneId = tz; d.items[idx].revision += 1
                    }
                    if let zidx = d.canvas?.zones.firstIndex(where: { $0.zoneId == tz }) {
                        d.canvas!.zones[zidx].revision += 1
                    }
                case .moveCanvasItem(let iid, let o):
                    if let idx = d.items.firstIndex(where: { $0.itemId == iid }) {
                        let old = d.items[idx].boardPosition!
                        d.items[idx].boardPosition = SpaceBoardPosition(x: o.x, y: o.y, width: old.width, height: old.height, zIndex: old.zIndex)
                        d.items[idx].revision += 1
                        if let z = d.items[idx].zoneId, let zidx = d.canvas?.zones.firstIndex(where: { $0.zoneId == z }) {
                            d.canvas!.zones[zidx].revision += 1
                        }
                    }
                case .transferItemZone(let iid, let sz, let tz, _):
                    if let idx = d.items.firstIndex(where: { $0.itemId == iid }) {
                        d.items[idx].zoneId = tz; d.items[idx].revision += 1
                    }
                    if let sidx = d.canvas?.zones.firstIndex(where: { $0.zoneId == sz }) { d.canvas!.zones[sidx].revision += 1 }
                    if let tidx = d.canvas?.zones.firstIndex(where: { $0.zoneId == tz }) { d.canvas!.zones[tidx].revision += 1 }
                case .extractItemFromZone(let iid, let sz, _):
                    if let idx = d.items.firstIndex(where: { $0.itemId == iid }) {
                        d.items[idx].zoneId = nil; d.items[idx].revision += 1
                    }
                    if let sidx = d.canvas?.zones.firstIndex(where: { $0.zoneId == sz }) { d.canvas!.zones[sidx].revision += 1 }
                case .dissolveZone(let zid):
                    d.canvas?.zones.removeAll(where: { $0.zoneId == zid })
                }
                try store.saveSpaceDocument(d)
                transport.deliver(jsonData(["type": "SPACE_CATALOG_CHANGED", "revision": String(nextRev)]))
                transport.deliver(snapshotJSON(from: d, flag: 1))
                let out = try await sendTask.value
                // Late duplicate/denied reply after completion must not reach subscribers.
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": op.opId, "status": "applied", "revision": String(nextRev)]))
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": op.opId, "status": "denied"]))
                try await Task.sleep(for: .milliseconds(5))
                try SharedSpaceCrypto.verifyOperation(op, authorPublicKeyB64: out.prepared.publicKeyB64)
                await check(out.status == "applied" && out.revision == nextRev && out.synced, "Swift guest \(label) applied, signed & synced")
                lastPrepared = out.prepared
            }

            await check(resultCount.count == actions.count, "only matched first zone replies reach event subscribers")

            // Mutual exclusion between SPACE_MOVE and SPACE_ZONE_COMMAND + bounded SPACE_MOVE timeout recovery.
            do {
                let latestDoc = try store.loadSpaceDocument(spaceId: sid)!
                guard let snapItem = (try JSONSerialization.jsonObject(with: snapshotJSON(from: latestDoc, flag: 1)) as? [String: Any])?["items"] as? [[String: Any]],
                      let firstRaw = snapItem.first else {
                    await check(false, "missing item for move exclusion test"); return
                }
                let dec = JSONDecoder()
                dec.keyDecodingStrategy = .convertFromSnakeCase
                let moveItem = try dec.decode(SharedSpaceGuestSession.CatalogItem.self, from: jsonData(firstRaw))

                // Active SPACE_MOVE blocks canSendZoneCommands, sendZoneCommand, and retryZoneCommand.
                _ = transport.popSent()
                let moveId = try await guest.move(moveItem, x: 25, y: 35, timeoutSeconds: 0.05)
                await check(!(await guest.canSendZoneCommands()), "active SPACE_MOVE disables canSendZoneCommands")
                var zoneBlockedByMove = false
                do { _ = try await guest.sendZoneCommand(.dissolveZone(zoneId: "z-b")) } catch { zoneBlockedByMove = true }
                await check(zoneBlockedByMove, "active SPACE_MOVE blocks sendZoneCommand")
                if let saved = lastPrepared {
                    var retryBlockedByMove = false
                    do { _ = try await guest.retryZoneCommand(saved) } catch { retryBlockedByMove = true }
                    await check(retryBlockedByMove, "active SPACE_MOVE blocks retryZoneCommand")
                }

                // Lost SPACE_MOVE_RESULT times out, refreshes catalog, re-enables zone commands, and ignores late reply.
                var sawMoveTimeoutRefresh = false
                for _ in 0..<50 {
                    if transport.popSent().contains(SharedSpaceGuestSession.CatalogReader.firstRequest) {
                        sawMoveTimeoutRefresh = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
                await check(sawMoveTimeoutRefresh, "lost SPACE_MOVE_RESULT times out and triggers catalog refresh")
                transport.deliver(snapshotJSON(from: latestDoc, flag: 1))
                for _ in 0..<50 where !(await guest.canSendZoneCommands()) { try await Task.sleep(for: .milliseconds(5)) }
                await check(await guest.canSendZoneCommands(), "zone commands resume after SPACE_MOVE timeout recovery")
                transport.deliver(jsonData(["type": "SPACE_MOVE_RESULT", "id": moveId, "status": "applied"]))
                try await Task.sleep(for: .milliseconds(10))
                await check(await guest.canSendZoneCommands(), "late SPACE_MOVE_RESULT after timeout does not close channel")

                // Active sendZoneCommand blocks move() and releases on denial.
                _ = transport.popSent()
                let zTask = Task { try await guest.sendZoneCommand(.renameZone(zoneId: "org-zone", title: "BlockMove"), timeoutSeconds: 2) }
                guard let zFrame = await waitForZoneCommandFrame(transport) else {
                    await check(false, "no zone frame for move exclusion"); zTask.cancel(); return
                }
                let zOp = try JSONDecoder().decode(SpaceOperation.self, from: Data((try JSONSerialization.jsonObject(with: zFrame) as! [String: String])["operation"]!.utf8))
                var moveBlockedByZone = false
                do { _ = try await guest.move(moveItem, x: 40, y: 50) } catch { moveBlockedByZone = true }
                await check(moveBlockedByZone, "active sendZoneCommand blocks SPACE_MOVE")
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": zOp.opId, "status": "denied"]))
                _ = try await zTask.value
                let move2 = try await guest.move(moveItem, x: 40, y: 50, timeoutSeconds: 2)
                transport.deliver(jsonData(["type": "SPACE_MOVE_RESULT", "id": move2, "status": "applied"]))
                for _ in 0..<50 where !(await guest.canSendZoneCommands()) { try await Task.sleep(for: .milliseconds(5)) }
                await check(await guest.canSendZoneCommands(), "SPACE_MOVE reply releases guard for zone commands")

                // Active retryZoneCommand also blocks move().
                if let saved = lastPrepared {
                    _ = transport.popSent()
                    let rTask = Task { try await guest.retryZoneCommand(saved, timeoutSeconds: 2) }
                    _ = await waitForZoneCommandFrame(transport)
                    var moveBlockedByRetry = false
                    do { _ = try await guest.move(moveItem, x: 45, y: 55) } catch { moveBlockedByRetry = true }
                    await check(moveBlockedByRetry, "active retryZoneCommand blocks SPACE_MOVE")
                    transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": saved.id, "status": "denied"]))
                    _ = try await rTask.value
                }
            }

            // Explicit retry with exact saved bytes returns duplicate and verifies exact frame reuse.
            if let saved = lastPrepared {
                _ = transport.popSent()
                let dupTask = Task { try await guest.retryZoneCommand(saved, timeoutSeconds: 2, syncFallbackSeconds: 0.02) }
                let dupFrame = await waitForZoneCommandFrame(transport)
                await check(dupFrame == saved.frame, "retryZoneCommand reuses exact saved frame bytes")
                let curRev = (try store.loadSpaceDocument(spaceId: sid)!).space.catalogRevision
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": saved.id, "status": "duplicate", "revision": String(curRev)]))
                let dupOut = try await dupTask.value
                await check(dupOut.status == "duplicate" && dupOut.revision == curRev && dupOut.synced, "duplicate retry synced cleanly")
            }

            // Missed SPACE_CATALOG_CHANGED triggers fallback refresh and syncs once snapshot arrives.
            do {
                _ = transport.popSent()
                let baseDoc = try store.loadSpaceDocument(spaceId: sid)!
                let targetRev = baseDoc.space.catalogRevision + 1
                let fbTask = Task { try await guest.sendZoneCommand(.renameZone(zoneId: "z-b", title: "Beta Fallback"), timeoutSeconds: 2, syncFallbackSeconds: 0.02) }
                guard let fbFrame = await waitForZoneCommandFrame(transport) else {
                    await check(false, "no frame sent for missed-change fallback"); fbTask.cancel(); return
                }
                let fbOp = try JSONDecoder().decode(SpaceOperation.self, from: Data((try JSONSerialization.jsonObject(with: fbFrame) as! [String: String])["operation"]!.utf8))
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": fbOp.opId, "status": "applied", "revision": String(targetRev)]))
                var sawRefresh = false
                for _ in 0..<50 {
                    if transport.popSent().contains(SharedSpaceGuestSession.CatalogReader.firstRequest) {
                        sawRefresh = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
                await check(sawRefresh, "missed SPACE_CATALOG_CHANGED triggers fallback catalog refresh")
                var fbDoc = baseDoc
                fbDoc.space.catalogRevision = targetRev
                if let idx = fbDoc.canvas?.zones.firstIndex(where: { $0.zoneId == "z-b" }) {
                    fbDoc.canvas!.zones[idx].title = "Beta Fallback"
                    fbDoc.canvas!.zones[idx].revision += 1
                }
                try store.saveSpaceDocument(fbDoc)
                transport.deliver(snapshotJSON(from: fbDoc, flag: 1))
                let fbOut = try await fbTask.value
                await check(fbOut.status == "applied" && fbOut.revision == targetRev && fbOut.synced, "missed-change fallback synced cleanly")
            }

            // SPACE_CATALOG_CHANGED + snapshot arriving BEFORE SPACE_ZONE_RESULT resolves immediately as synced.
            do {
                _ = transport.popSent()
                let baseDoc = try store.loadSpaceDocument(spaceId: sid)!
                let targetRev = baseDoc.space.catalogRevision + 1
                let preTask = Task { try await guest.sendZoneCommand(.renameZone(zoneId: "z-b", title: "Beta PreAck"), timeoutSeconds: 2, syncFallbackSeconds: 0.5) }
                guard let preFrame = await waitForZoneCommandFrame(transport) else {
                    await check(false, "no frame sent for pre-ACK race"); preTask.cancel(); return
                }
                let preOp = try JSONDecoder().decode(SpaceOperation.self, from: Data((try JSONSerialization.jsonObject(with: preFrame) as! [String: String])["operation"]!.utf8))
                var preDoc = baseDoc
                preDoc.space.catalogRevision = targetRev
                if let idx = preDoc.canvas?.zones.firstIndex(where: { $0.zoneId == "z-b" }) {
                    preDoc.canvas!.zones[idx].title = "Beta PreAck"
                    preDoc.canvas!.zones[idx].revision += 1
                }
                try store.saveSpaceDocument(preDoc)
                transport.deliver(jsonData(["type": "SPACE_CATALOG_CHANGED", "revision": String(targetRev)]))
                for _ in 0..<50 {
                    if transport.popSent().contains(SharedSpaceGuestSession.CatalogReader.firstRequest) { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                transport.deliver(snapshotJSON(from: preDoc, flag: 1))
                for _ in 0..<50 where !(await guest.canSendZoneCommands()) { try await Task.sleep(for: .milliseconds(5)) }
                transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": preOp.opId, "status": "applied", "revision": String(targetRev)]))
                let preOut = try await preTask.value
                await check(preOut.status == "applied" && preOut.revision == targetRev && preOut.synced, "pre-ACK catalog advance resolves immediately as synced")
            }

            // Foreign rename_zone denied without revision.
            _ = transport.popSent()
            let denyTask = Task { try await guest.sendZoneCommand(.renameZone(zoneId: "org-zone", title: "Hijack"), timeoutSeconds: 2) }
            guard let denyFrame = await waitForZoneCommandFrame(transport) else {
                await check(false, "no frame sent for foreign rename"); denyTask.cancel(); return
            }
            let denyOp = try JSONDecoder().decode(SpaceOperation.self, from: Data((try JSONSerialization.jsonObject(with: denyFrame) as! [String: String])["operation"]!.utf8))
            transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": denyOp.opId, "status": "denied"]))
            let denyOut = try await denyTask.value
            await check(denyOut.status == "denied" && denyOut.revision == nil && denyOut.synced, "foreign rename_zone denied without revision")

            // Conflict triggers refresh without auto-retry.
            _ = transport.popSent()
            let curDoc = try store.loadSpaceDocument(spaceId: sid)!
            let cfTask = Task { try await guest.sendZoneCommand(.moveZone(zoneId: "z-b", worldOrigin: .init(x: 1, y: 2)), timeoutSeconds: 2) }
            guard let cfFrame = await waitForZoneCommandFrame(transport) else {
                await check(false, "no frame sent for conflict test"); cfTask.cancel(); return
            }
            let cfOp = try JSONDecoder().decode(SpaceOperation.self, from: Data((try JSONSerialization.jsonObject(with: cfFrame) as! [String: String])["operation"]!.utf8))
            transport.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": cfOp.opId, "status": "conflict", "revision": String(curDoc.space.catalogRevision + 5)]))
            let cfOut = try await cfTask.value
            await check(cfOut.status == "conflict" && cfOut.revision == curDoc.space.catalogRevision + 5 && !cfOut.synced,
                  "conflict returns revision without auto-retry")
            let afterCfFrames = transport.popSent()
            await check(afterCfFrames.contains { $0 == SharedSpaceGuestSession.CatalogReader.firstRequest }, "conflict triggers catalog refresh")
            var refreshedDoc = curDoc
            refreshedDoc.space.catalogRevision += 5
            transport.deliver(snapshotJSON(from: refreshedDoc, flag: 1))
            for _ in 0..<50 where !(await guest.canSendZoneCommands()) { try await Task.sleep(for: .milliseconds(5)) }

            // Timeout yields timeout status and refreshes.
            _ = transport.popSent()
            let toTask = Task { try await guest.sendZoneCommand(.moveZone(zoneId: "z-b", worldOrigin: .init(x: 3, y: 4)), timeoutSeconds: 0.05) }
            let toOut = try await toTask.value
            await check(toOut.status == "timeout" && !toOut.synced, "timeout yields timeout status")
            transport.deliver(snapshotJSON(from: refreshedDoc, flag: 1))
            for _ in 0..<50 where !(await guest.canSendZoneCommands()) { try await Task.sleep(for: .milliseconds(5)) }

            // SCTP limit blocks oversized frame.
            transport.setMaxMessageSize(80)
            var capped = false
            do { _ = try await guest.sendZoneCommand(.dissolveZone(zoneId: "z-b")) } catch { capped = true }
            await check(capped, "SCTP limit blocks oversized zone command frame")
            transport.setMaxMessageSize(65_536)

            // Disconnect before ACK yields unknown; retry rejected on new temporary guest session.
            _ = transport.popSent()
            let unkTask = Task { try await guest.sendZoneCommand(.dissolveZone(zoneId: "z-b"), timeoutSeconds: 2) }
            _ = await waitForZoneCommandFrame(transport)
            transport.close()
            let unkOut = try await unkTask.value
            await check(unkOut.status == "unknown" && !unkOut.synced, "disconnect before ACK yields unknown")

            let newGuest = try SharedSpaceGuestSession(link: invite, name: "NewTemp", pin: "0429")
            let newTransport = MockGuestTransport()
            let newRun = Task { try? await newGuest.runCatalogForTesting(role: .member, transport: newTransport) }
            defer { Task { await newGuest.stop() }; newRun.cancel() }
            for _ in 0..<50 where newTransport.popSent().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            newTransport.deliver(snapshotJSON(from: refreshedDoc, flag: 1))
            for _ in 0..<50 where !(await newGuest.canSendZoneCommands()) { try await Task.sleep(for: .milliseconds(5)) }
            var crossRejected = false
            do { _ = try await newGuest.retryZoneCommand(unkOut.prepared) } catch { crossRejected = true }
            await check(crossRejected, "retryZoneCommand rejected on a new temporary guest session")
            await newGuest.stop()
        }

        // 3. Viewer cannot send.
        do {
            let viewer = try SharedSpaceGuestSession(link: invite, name: "Viewer", pin: "0429")
            let vt = MockGuestTransport()
            let vRun = Task { try? await viewer.runCatalogForTesting(role: .viewer, transport: vt) }
            defer { Task { await viewer.stop() }; vRun.cancel() }
            for _ in 0..<50 where vt.popSent().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            vt.deliver(snapshotJSON(from: doc, flag: 1))
            try await Task.sleep(for: .milliseconds(15))
            await check(!(await viewer.canSendZoneCommands()), "viewer cannot send zone commands")
            var viewerRejected = false
            do { _ = try await viewer.sendZoneCommand(.dissolveZone(zoneId: "org-zone")) } catch { viewerRejected = true }
            await check(viewerRejected, "viewer sendZoneCommand throws")
            await viewer.stop()
        }

        // 4. Portable zone_delta v1 vectors, alternation, and 50 ms ACK timer cancellation.
        let vecURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("fixtures/stage7/zone-delta-vectors.json")
        let vecData = try Data(contentsOf: vecURL)
        let vecRoot = try JSONSerialization.jsonObject(with: vecData) as! [String: Any]
        let vecSpaceId = vecRoot["space_id"] as! String

        func loadSnap(_ raw: [String: Any]) throws -> SharedSpaceGuestSession.Snapshot {
            let zones = raw["zones"] as! [[String: Any]]
            let items = raw["items"] as! [[String: Any]]
            var reader = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: vecSpaceId)
            var result: SharedSpaceGuestSession.Snapshot?
            var offset = 0
            while offset < zones.count {
                let end = min(offset + 200, zones.count)
                var page: [String: Any] = [
                    "type": "SPACE_CATALOG_SNAPSHOT", "catalog_version": 2,
                    "zone_commands_version": raw["zone_commands_version"] ?? 1,
                    "space_id": vecSpaceId, "revision": raw["revision"]!,
                    "access_generation": raw["access_generation"]!,
                    "space": raw["space"]!, "offset": offset,
                    "zones": Array(zones[offset..<end]), "items": [],
                ]
                if end < zones.count + items.count { page["next"] = end }
                switch try reader.append(jsonData(page)) {
                case .complete(let s): result = s
                case .request: break
                }
                offset = end
            }
            var itemIdx = 0
            while itemIdx < items.count {
                let end = min(itemIdx + 200, items.count)
                var page: [String: Any] = [
                    "type": "SPACE_CATALOG_SNAPSHOT", "catalog_version": 2,
                    "zone_commands_version": raw["zone_commands_version"] ?? 1,
                    "space_id": vecSpaceId, "revision": raw["revision"]!,
                    "access_generation": raw["access_generation"]!,
                    "space": raw["space"]!, "offset": offset,
                    "zones": [], "items": Array(items[itemIdx..<end]),
                ]
                if end < items.count { page["next"] = offset + (end - itemIdx) }
                switch try reader.append(jsonData(page)) {
                case .complete(let s): result = s
                case .request: break
                }
                offset += (end - itemIdx)
                itemIdx = end
            }
            return result!
        }

        for vec in vecRoot["valid"] as! [[String: Any]] {
            let name = vec["name"] as! String
            var base = vec["base_snapshot"] as! [String: Any]
            var changes = (vec["changes"] as? [[String: Any]]) ?? []
            var expectedRev = vec["expected_revision"] as? String ?? ""
            var expectedZones = vec["expected_zones"] as? [[String: Any]] ?? []
            var expectedItems = vec["expected_items"] as? [[String: Any]] ?? []
            if let count = vec["generated_child_count"] as? Int {
                let tpl = base["child_template"] as! [String: Any]
                var zones = base["zones"] as! [[String: Any]]
                let zone = zones[0]
                let zId = zone["zone_id"] as! String
                let zx = (zone["board_x"] as! NSNumber).doubleValue
                let zy = (zone["board_y"] as! NSNumber).doubleValue
                let prefix = tpl["prefix"] as! String
                let sx = (tpl["local_x_step"] as! NSNumber).doubleValue
                let sy = (tpl["local_y_step"] as! NSNumber).doubleValue
                let gen = base["access_generation"] as! String
                let baseZRev = UInt64(zone["revision"] as! String)!
                var items = base["items"] as! [[String: Any]]
                var locals: [(id: String, lx: Double, ly: Double, rev: String)] = []
                for i in 0..<count {
                    let lx = 10 + Double(i % 10) * sx
                    let ly = 15 + Double(i / 10) * sy
                    let iid = "\(prefix)\(i)"
                    let ir = String(baseZRev + UInt64(i))
                    locals.append((iid, lx, ly, ir))
                    items.append([
                        "item_id": iid, "author_device_id": "host-a", "kind": "note",
                        "title": "Card \(i)", "zone_id": zId, "item_revision": ir,
                        "access_generation": gen, "board_x": zx + lx, "board_y": zy + ly,
                        "board_width": tpl["width"]!, "board_height": tpl["height"]!,
                        "board_z_index": (tpl["z_index_base"] as! Int) + i,
                    ])
                }
                base["items"] = items
                base.removeValue(forKey: "child_template")
                var rev = UInt64(base["revision"] as! String)!
                var zRev = baseZRev
                let origins = vec["move_origins"] as! [[String: Any]]
                for o in origins {
                    let ox = (o["x"] as! NSNumber).doubleValue
                    let oy = (o["y"] as! NSNumber).doubleValue
                    changes.append([
                        "type": "SPACE_CATALOG_CHANGED", "base": String(rev), "revision": String(rev + 1),
                        "zone_delta": [
                            "version": 1, "kind": "move_zone", "access_generation": gen,
                            "zone_id": zId, "base_zone_revision": String(zRev),
                            "zone_revision": String(zRev + 1), "board_x": ox, "board_y": oy,
                            "items": locals.map { ["item_id": $0.id, "board_x": ox + $0.lx, "board_y": oy + $0.ly] },
                        ] as [String: Any],
                    ])
                    rev += 1
                    zRev += 1
                }
                let last = origins.last!
                let lx0 = (last["x"] as! NSNumber).doubleValue
                let ly0 = (last["y"] as! NSNumber).doubleValue
                zones[0]["revision"] = String(zRev)
                zones[0]["board_x"] = lx0
                zones[0]["board_y"] = ly0
                expectedRev = String(rev)
                expectedZones = zones
                expectedItems = items.map { it in
                    let id = it["item_id"] as! String
                    if let l = locals.first(where: { $0.id == id }) {
                        return ["item_id": id, "board_x": lx0 + l.lx, "board_y": ly0 + l.ly,
                                "item_revision": l.rev, "zone_id": zId]
                    }
                    return ["item_id": id, "board_x": it["board_x"]!, "board_y": it["board_y"]!,
                            "item_revision": it["item_revision"]!, "zone_id": it["zone_id"] ?? NSNull()]
                }
            }
            var snap = try loadSnap(base)
            var ok = true
            for ch in changes {
                guard let next = SharedSpaceGuestSession.applyZoneDeltaFrameForTesting(jsonData(ch), to: snap) else {
                    ok = false; break
                }
                snap = next
            }
            await check(ok && String(snap.revision) == expectedRev && snap.supportsZoneCommands,
                  "zone_delta vector \(name) applied cleanly")
            if ok {
                for ez in expectedZones {
                    let az = snap.zones.first { $0.zoneId == ez["zone_id"] as! String }
                    await check(az != nil && az!.revision == ez["revision"] as! String
                          && az!.boardX == (ez["board_x"] as! NSNumber).doubleValue
                          && az!.boardY == (ez["board_y"] as! NSNumber).doubleValue,
                          "zone_delta vector \(name) zone \(ez["zone_id"]!) exact")
                }
                var itemsMatch = snap.items.count == expectedItems.count
                for ei in expectedItems where itemsMatch {
                    guard let ai = snap.items.first(where: { $0.itemId == ei["item_id"] as! String }) else {
                        itemsMatch = false; break
                    }
                    let ezId = ei["zone_id"] as? String
                    itemsMatch = ai.boardX == (ei["board_x"] as! NSNumber).doubleValue
                        && ai.boardY == (ei["board_y"] as! NSNumber).doubleValue
                        && ai.itemRevision == ei["item_revision"] as? String
                        && ai.zoneId == ezId
                }
                await check(itemsMatch, "zone_delta vector \(name) all items exact")
            }
        }

        let fbSnap = try loadSnap(vecRoot["fallback_base_snapshot"] as! [String: Any])
        for fc in vecRoot["fallback_cases"] as! [[String: Any]] {
            let name = fc["name"] as! String
            let ch = fc["change"] as! [String: Any]
            await check(SharedSpaceGuestSession.applyZoneDeltaFrameForTesting(jsonData(ch), to: fbSnap) == nil,
                  "zone_delta fallback vector \(name) rejected without mutation")
        }

        // Live MockGuestTransport: delta cancels 50 ms ACK fallback timer and triggers 0 SPACE_SYNC_REQUEST.
        do {
            let dGuest = try SharedSpaceGuestSession(link: invite, name: "DeltaGuest", pin: "0429")
            let dt = MockGuestTransport()
            let dRun = Task { try? await dGuest.runCatalogForTesting(role: .member, transport: dt) }
            defer { Task { await dGuest.stop() }; dRun.cancel() }
            for _ in 0..<50 where dt.popSent().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            let dBase = try store.loadSpaceDocument(spaceId: sid)!
            dt.deliver(snapshotJSON(from: dBase, flag: 1))
            for _ in 0..<50 where !(await dGuest.canSendZoneCommands()) { try await Task.sleep(for: .milliseconds(5)) }
            _ = dt.popSent()
            let mvTask = Task { try await dGuest.sendZoneCommand(.moveZone(zoneId: "z-b", worldOrigin: .init(x: 42, y: -13)), timeoutSeconds: 2, syncFallbackSeconds: 0.05) }
            var mvFrameOpt: Data?
            for _ in 0..<100 {
                if let f = dt.popSent().first(where: { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["type"] as? String == "SPACE_ZONE_COMMAND" }) {
                    mvFrameOpt = f
                    break
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard let mvFrame = mvFrameOpt else {
                await check(false, "no frame sent for delta ACK timer test"); mvTask.cancel(); return
            }
            let mvOp = try JSONDecoder().decode(SpaceOperation.self, from: Data((try JSONSerialization.jsonObject(with: mvFrame) as! [String: String])["operation"]!.utf8))
            let targetRev = dBase.space.catalogRevision + 1
            let z = dBase.canvas!.zones.first { $0.zoneId == "z-b" }!
            let children = dBase.items.filter { !$0.deleted && $0.zoneId == "z-b" }
            let dx = 42 - z.boardPosition.x
            let dy = -13 - z.boardPosition.y
            let childDeltas: [[String: Any]] = children.map { item in
                let wp = dBase.worldPosition(for: item)!
                return ["item_id": item.itemId, "board_x": wp.x + dx, "board_y": wp.y + dy]
            }
            dt.deliver(jsonData(["type": "SPACE_ZONE_RESULT", "id": mvOp.opId, "status": "applied", "revision": String(targetRev)]))
            dt.deliver(jsonData([
                "type": "SPACE_CATALOG_CHANGED", "base": String(dBase.space.catalogRevision), "revision": String(targetRev),
                "zone_delta": [
                    "version": 1, "kind": "move_zone", "access_generation": String(dBase.space.accessGeneration),
                    "zone_id": "z-b", "base_zone_revision": String(z.revision), "zone_revision": String(z.revision + 1),
                    "board_x": 42, "board_y": -13, "items": childDeltas,
                ] as [String: Any],
            ]))
            let mvOut = try await mvTask.value
            try await Task.sleep(for: .milliseconds(110))
            let afterFrames = dt.popSent()
            await check(mvOut.status == "applied" && mvOut.synced && !afterFrames.contains(SharedSpaceGuestSession.CatalogReader.firstRequest),
                  "Swift guest delta cancels 50 ms ACK fallback timer (0 SPACE_SYNC_REQUEST)")
            await dGuest.stop()
        }
        #endif
    }

    private static func verifyZoneDragArbitration(check: @MainActor (Bool, String) -> Void) async throws {
        func jsonData(_ obj: [String: Any]) -> Data {
            try! JSONSerialization.data(withJSONObject: obj)
        }
        let sid = "space-zone-drag-test"
        let fixtureURL = URL(fileURLWithPath: "fixtures/stage7/space-zone-drag-vectors.json")
        let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [String: Any]

        // 1. Snapshot capability vectors from shared fixture.
        for vec in fixture["snapshot_capabilities"] as! [[String: Any]] {
            let label = vec["label"] as! String
            let flags = vec["page"] as! [String: Any]
            var page: [String: Any] = [
                "type": "SPACE_CATALOG_SNAPSHOT", "revision": "10", "offset": 0,
                "space": ["title": "Caps", "preferred_view": "board"],
                "items": [["item_id": "c1", "author_device_id": "h", "kind": "note", "title": "Card 1",
                           "item_revision": "1", "access_generation": "7",
                           "board_x": 0.0, "board_y": 0.0, "board_width": 120.0, "board_height": 80.0, "board_z_index": 1]]
            ]
            if let catVer = flags["catalog_version"] as? Int, catVer == 2 {
                page["catalog_version"] = 2
                page["space_id"] = sid
                page["access_generation"] = "7"
                page["zones"] = []
                for key in ["zone_commands_version", "cursor_version", "drag_version", "zone_drag_version"] {
                    if let val = flags[key] { page[key] = val }
                }
            } else {
                page["items"] = [["item_id": "c1", "author_device_id": "h", "kind": "note", "title": "Old"]]
            }
            var r = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: sid)
            guard case .complete(let snap) = try r.append(jsonData(page)) else {
                await check(false, "snapshot cap vector failed to complete: \(label)"); continue
            }
            await check(
                snap.supportsZoneCommands == (vec["supportsZoneCommands"] as! Bool)
                && snap.supportsCursors == (vec["supportsCursors"] as! Bool)
                && snap.supportsDrag == (vec["supportsDrag"] as! Bool)
                && snap.supportsZoneDrag == (vec["supportsZoneDrag"] as! Bool),
                "snapshot capability vector: \(label)"
            )
        }

        // Mixed pages and draft restart reset for zone_drag_version.
        func fullV2Page(revision: String = "10", offset: Int = 0, next: Int? = nil,
                        items: [[String: Any]]? = nil, zoneDrag: Any? = 1, includeZoneDrag: Bool = true) -> Data {
            var p: [String: Any] = [
                "type": "SPACE_CATALOG_SNAPSHOT", "catalog_version": 2, "space_id": sid,
                "revision": revision, "access_generation": "7", "offset": offset,
                "space": ["title": "Caps", "preferred_view": "board"], "zones": [],
                "items": items ?? [["item_id": "c1", "author_device_id": "h", "kind": "note", "title": "C1",
                                    "item_revision": "1", "access_generation": "7",
                                    "board_x": 0.0, "board_y": 0.0, "board_width": 120.0, "board_height": 80.0, "board_z_index": 1]],
                "zone_commands_version": 1, "cursor_version": 1, "drag_version": 1,
            ]
            if let next { p["next"] = next }
            if includeZoneDrag, let zoneDrag { p["zone_drag_version"] = zoneDrag }
            return jsonData(p)
        }
        for (label, p1, p2) in [
            ("1 then missing", fullV2Page(next: 1, zoneDrag: 1), fullV2Page(offset: 1, items: [], includeZoneDrag: false)),
            ("missing then 1", fullV2Page(next: 1, includeZoneDrag: false), fullV2Page(offset: 1, items: [], zoneDrag: 1)),
            ("1 then bool true", fullV2Page(next: 1, zoneDrag: 1), fullV2Page(offset: 1, items: [], zoneDrag: true)),
        ] {
            var r = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: sid)
            guard case .request = try r.append(p1),
                  case .complete(let s) = try r.append(p2) else {
                await check(false, "mixed zone_drag pages decode: \(label)"); continue
            }
            await check(s.supportsDrag && !s.supportsZoneDrag, "mixed zone_drag pages disable extended drag: \(label)")
        }
        var rRestart = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: sid)
        guard case .request = try rRestart.append(fullV2Page(revision: "10", next: 1, zoneDrag: 1)),
              case .complete(let sRestart) = try rRestart.append(fullV2Page(revision: "11", offset: 0, includeZoneDrag: false)) else {
            await check(false, "zone_drag restart decode"); return
        }
        await check(!sRestart.supportsZoneDrag && sRestart.supportsDrag, "CatalogReader restart clears zone_drag_version")

        // Preservation of supportsZoneDrag across applyZoneDelta.
        var rDelta = SharedSpaceGuestSession.CatalogReader(expectedSpaceId: sid)
        let dz: [[String: Any]] = [["zone_id": "z1", "title": "Z1", "revision": "1",
                                    "board_x": 0.0, "board_y": 0.0, "board_width": 200.0, "board_height": 150.0, "board_z_index": 0]]
        let di: [[String: Any]] = [["item_id": "c1", "author_device_id": "h", "kind": "note", "title": "C1",
                                    "zone_id": "z1", "item_revision": "1", "access_generation": "7",
                                    "board_x": 10.0, "board_y": 20.0, "board_width": 100.0, "board_height": 60.0, "board_z_index": 1]]
        guard case .complete(let baseDeltaSnap) = try rDelta.append(jsonData([
            "type": "SPACE_CATALOG_SNAPSHOT", "catalog_version": 2, "space_id": sid,
            "revision": "10", "access_generation": "7", "offset": 0,
            "space": ["title": "Caps", "preferred_view": "board"], "zones": dz, "items": di,
            "zone_commands_version": 1, "cursor_version": 1, "drag_version": 1, "zone_drag_version": 1,
        ])) else { await check(false, "zone_delta base snap"); return }
        #if DEBUG
        let movedSnap = SharedSpaceGuestSession.applyZoneDeltaFrameForTesting(jsonData([
            "type": "SPACE_CATALOG_CHANGED", "base": "10", "revision": "11",
            "zone_delta": [
                "version": 1, "kind": "move_zone", "access_generation": "7",
                "zone_id": "z1", "base_zone_revision": "1", "zone_revision": "2",
                "board_x": 50.0, "board_y": 60.0,
                "items": [["item_id": "c1", "board_x": 60.0, "board_y": 80.0]],
            ] as [String: Any],
        ]), to: baseDeltaSnap)
        await check(movedSnap?.supportsZoneDrag == true && movedSnap?.supportsDrag == true && movedSnap?.supportsCursors == true,
                    "zone_delta preserves all drag and zone_drag flags")
        #endif

        // 2. Host session DEBUG tests: grant failure ordering, untokenized bypasses, token abuse, same-ID, legacy subscriber.
        #if DEBUG
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dd-zdrag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let store = try SharedSpaceStore(directoryURL: root)
        let access = SharedSpaceAccessController(store: store)
        let owner = SharedSpaceDeviceIdentity()
        let m1 = SharedSpaceDeviceIdentity()
        let m2 = SharedSpaceDeviceIdentity()
        let created = try access.createSpace(title: "ZDrag", mode: .board, organizerIdentity: owner,
                                             organizerDisplayName: "Owner", nowMs: nowMs)
        let spId = created.document.space.spaceId
        let inv = created.inviteLink
        for peer in [m1, m2] {
            _ = try access.submitJoinRequest(spaceId: spId, inviteId: inv.inviteId,
                                             providedSecretHashHex: inv.inviteSecretHashHex,
                                             deviceId: peer.deviceId, publicKeyB64: peer.publicKeyB64,
                                             displayName: "Peer", isTemporaryGuest: true, nowMs: nowMs)
            try access.admitPendingMember(spaceId: spId, actorDeviceId: owner.deviceId,
                                          targetDeviceId: peer.deviceId, assignedRole: .member, nowMs: nowMs)
        }
        let legacyPeer = SharedSpaceDeviceIdentity()
        _ = try access.submitJoinRequest(spaceId: spId, inviteId: inv.inviteId,
                                         providedSecretHashHex: inv.inviteSecretHashHex,
                                         deviceId: legacyPeer.deviceId, publicKeyB64: legacyPeer.publicKeyB64,
                                         displayName: "Legacy", isTemporaryGuest: true, nowMs: nowMs)
        try access.admitPendingMember(spaceId: spId, actorDeviceId: owner.deviceId,
                                      targetDeviceId: legacyPeer.deviceId, assignedRole: .member, nowMs: nowMs)
        var doc = try store.loadSpaceDocument(spaceId: spId)!.migratedToCanvas()
        doc.canvas!.zones = [
            SpaceCanvasZone(zoneId: "z-a", title: "ZA", authorDeviceId: m1.deviceId, revision: 1,
                            boardPosition: .init(x: 10, y: 20, width: 300, height: 200, zIndex: 0)),
            SpaceCanvasZone(zoneId: "z-b", title: "ZB", authorDeviceId: m1.deviceId, revision: 1,
                            boardPosition: .init(x: 400, y: 20, width: 300, height: 200, zIndex: 1)),
            SpaceCanvasZone(zoneId: "same-id", title: "SameZone", authorDeviceId: m1.deviceId, revision: 1,
                            boardPosition: .init(x: 800, y: 20, width: 250, height: 150, zIndex: 2)),
        ]
        doc.items = [
            SpaceItem(itemId: "child-1", spaceId: spId, kind: .note, authorDeviceId: owner.deviceId,
                      title: "Child 1", noteText: "c1",
                      boardPosition: .init(x: 20, y: 30, width: 100, height: 60, zIndex: 3),
                      zoneId: "z-a", revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false),
            SpaceItem(itemId: "loose-1", spaceId: spId, kind: .note, authorDeviceId: owner.deviceId,
                      title: "Loose 1", noteText: "l1",
                      boardPosition: .init(x: 100, y: 300, width: 100, height: 60, zIndex: 4),
                      zoneId: nil, revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false),
            SpaceItem(itemId: "same-id", spaceId: spId, kind: .note, authorDeviceId: owner.deviceId,
                      title: "SameCard", noteText: "sc",
                      boardPosition: .init(x: 300, y: 300, width: 100, height: 60, zIndex: 5),
                      zoneId: nil, revision: 1, createdAtMs: nowMs, updatedAtMs: nowMs, deleted: false),
        ]
        try store.saveSpaceDocument(doc)
        let gen = doc.space.accessGeneration

        let host = SharedSpaceHostSession.makeForTesting(invite: inv, organizer: owner.deviceId, access: access)
        let t1 = MockZoneTransport(), t2 = MockZoneTransport(), tLegacy = MockZoneTransport()
        await host.attachTestChannel(id: m1.deviceId, nonce: "n1", transport: t1, verified: true, verifiedKey: m1.publicKeyB64, catalogVersion: 2)
        await host.attachTestChannel(id: m2.deviceId, nonce: "n2", transport: t2, verified: true, verifiedKey: m2.publicKeyB64, catalogVersion: 2)
        await host.attachTestChannel(id: legacyPeer.deviceId, nonce: "nl", transport: tLegacy, verified: true, verifiedKey: legacyPeer.publicKeyB64, catalogVersion: 2)
        let syncV2 = jsonData(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2])
        _ = await host.deliverTestEvent(.dataChannelMessage(syncV2), id: m1.deviceId, nonce: "n1")
        _ = await host.deliverTestEvent(.dataChannelMessage(syncV2), id: m2.deviceId, nonce: "n2")
        _ = await host.deliverTestEvent(.dataChannelMessage(syncV2), id: legacyPeer.deviceId, nonce: "nl")
        _ = await host.deliverTestEvent(.dataChannelMessage(jsonData(["type": "SPACE_DRAG_SUBSCRIBE", "zone_drag_version": 1])), id: m1.deviceId, nonce: "n1")
        _ = await host.deliverTestEvent(.dataChannelMessage(jsonData(["type": "SPACE_DRAG_SUBSCRIBE", "zone_drag_version": 1])), id: m2.deviceId, nonce: "n2")
        _ = await host.deliverTestEvent(.dataChannelMessage(jsonData(["type": "SPACE_DRAG_SUBSCRIBE"])), id: legacyPeer.deviceId, nonce: "nl")
        t1.clear(); t2.clear(); tLegacy.clear()

        func parseMsgs(_ t: MockZoneTransport) -> [[String: Any]] {
            t.snapshot().compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        func signZone(_ actor: SharedSpaceDeviceIdentity, id: String, kind: SpaceZoneCommandKind) throws -> SpaceOperation {
            try SharedSpaceSyncEngine.signZoneCommand(identity: actor, command: SpaceZoneCommand(
                opId: id, spaceId: spId, accessGeneration: gen, createdAtMs: nowMs + 10, kind: kind))
        }
        func zoneCmdFrame(_ op: SpaceOperation, dragToken: String? = nil) -> Data {
            var env: [String: Any] = ["type": "SPACE_ZONE_COMMAND", "operation": String(decoding: try! JSONEncoder().encode(op), as: UTF8.self)]
            if let dragToken { env["drag_token"] = dragToken }
            return jsonData(env)
        }

        // 2a. Grant delivery failure ordering: owner send fails -> observer MUST get granted strictly before released.
        t1.failNextSend = true
        _ = await host.deliverTestEvent(.dataChannelMessage(jsonData([
            "type": "SPACE_DRAG_BEGIN", "target_kind": "zone", "target_id": "z-a", "revision": "1"
        ])), id: m1.deviceId, nonce: "n1")
        let obsFailMsgs = parseMsgs(t2)
        let m1StillOpen = await host.isChannelOpen(m1.deviceId, nonce: "n1")
        await check(obsFailMsgs.count == 2
                    && obsFailMsgs[0]["status"] as? String == "granted"
                    && obsFailMsgs[1]["status"] as? String == "released"
                    && obsFailMsgs[0]["token"] as? String == obsFailMsgs[1]["token"] as? String
                    && !m1StillOpen,
                    "grant send failure delivers granted strictly before released on healthy observer and closes failed owner")
        await check(parseMsgs(tLegacy).isEmpty, "legacy subscriber receives zero extended zone drag events on grant/release")

        // Re-attach m1 for remaining tests.
        let t1b = MockZoneTransport()
        await host.attachTestChannel(id: m1.deviceId, nonce: "n1b", transport: t1b, verified: true, verifiedKey: m1.publicKeyB64, catalogVersion: 2)
        _ = await host.deliverTestEvent(.dataChannelMessage(syncV2), id: m1.deviceId, nonce: "n1b")
        _ = await host.deliverTestEvent(.dataChannelMessage(jsonData(["type": "SPACE_DRAG_SUBSCRIBE", "zone_drag_version": 1])), id: m1.deviceId, nonce: "n1b")
        t1b.clear(); t2.clear(); tLegacy.clear()

        // 2b. Lock z-a and verify all untokenized bypass commands are denied with unchanged store.
        let beforeLock = try store.loadSpaceDocument(spaceId: spId)!
        _ = await host.deliverTestEvent(.dataChannelMessage(jsonData([
            "type": "SPACE_DRAG_BEGIN", "target_kind": "zone", "target_id": "z-a", "revision": "1"
        ])), id: m1.deviceId, nonce: "n1b")
        let zoneTok = parseMsgs(t1b).first?["token"] as? String ?? ""
        await check(!zoneTok.isEmpty && zoneTok != "0", "m1 granted zone lock")
        t1b.clear(); t2.clear(); tLegacy.clear()

        let bypassOps: [(String, SpaceOperation)] = [
            ("move_zone", try signZone(m2, id: "bp-mvz", kind: .moveZone(zoneId: "z-a", baseZoneRevision: 1, worldOrigin: .init(x: 99, y: 99)))),
            ("move_canvas_item child", try signZone(m2, id: "bp-mvi", kind: .moveCanvasItem(itemId: "child-1", baseItemRevision: 1, expectedZoneId: "z-a", baseZoneRevision: 1, targetWorldOrigin: .init(x: 50, y: 50)))),
            ("put_item_in_zone", try signZone(m2, id: "bp-put", kind: .putItemInZone(itemId: "loose-1", baseItemRevision: 1, targetZoneId: "z-a", baseTargetZoneRevision: 1, targetWorldOrigin: nil))),
            ("extract_item_from_zone", try signZone(m2, id: "bp-ext", kind: .extractItemFromZone(itemId: "child-1", baseItemRevision: 1, sourceZoneId: "z-a", baseSourceZoneRevision: 1, targetWorldOrigin: nil))),
            ("transfer_item_zone", try signZone(m2, id: "bp-trf", kind: .transferItemZone(itemId: "child-1", baseItemRevision: 1, sourceZoneId: "z-a", baseSourceZoneRevision: 1, targetZoneId: "z-b", baseTargetZoneRevision: 1, targetWorldOrigin: nil))),
            ("rename_zone by owner", try signZone(m1, id: "bp-ren", kind: .renameZone(zoneId: "z-a", baseZoneRevision: 1, title: "Renamed"))),
            ("dissolve_zone by owner", try signZone(m1, id: "bp-dis", kind: .dissolveZone(zoneId: "z-a", baseZoneRevision: 1))),
        ]
        for (label, op) in bypassOps {
            let actorId = op.authorDeviceId
            let actorNonce = actorId == m1.deviceId ? "n1b" : "n2"
            let actorTr = actorId == m1.deviceId ? t1b : t2
            actorTr.clear()
            _ = await host.deliverTestEvent(.dataChannelMessage(zoneCmdFrame(op)), id: actorId, nonce: actorNonce)
            let msgs = parseMsgs(actorTr)
            await check(msgs.count == 1 && msgs[0]["type"] as? String == "SPACE_ZONE_RESULT" && msgs[0]["status"] as? String == "denied",
                        "untokenized \(label) blocked during zone drag")
        }
        await check(try store.loadSpaceDocument(spaceId: spId)! == beforeLock, "all blocked bypass commands leave document unchanged")

        // 2c. Token abuse: foreign token denied (lease stays active); target substitution rolls back and denies.
        t2.clear()
        let foreignOp = try signZone(m2, id: "ab-for", kind: .moveZone(zoneId: "z-a", baseZoneRevision: 1, worldOrigin: .init(x: 1, y: 2)))
        _ = await host.deliverTestEvent(.dataChannelMessage(zoneCmdFrame(foreignOp, dragToken: zoneTok)), id: m2.deviceId, nonce: "n2")
        await check(parseMsgs(t2).first?["status"] as? String == "denied", "foreign drag_token denied")
        t1b.clear(); t2.clear()
        let substOp = try signZone(m1, id: "ab-sub", kind: .moveZone(zoneId: "z-b", baseZoneRevision: 1, worldOrigin: .init(x: 1, y: 2)))
        _ = await host.deliverTestEvent(.dataChannelMessage(zoneCmdFrame(substOp, dragToken: zoneTok)), id: m1.deviceId, nonce: "n1b")
        let substMsgs = parseMsgs(t1b)
        await check(substMsgs.count == 2 && substMsgs[0]["status"] as? String == "released" && substMsgs[1]["status"] as? String == "denied",
                    "target substitution releases lease and denies write")
        // Non-move action with active drag_token also releases and denies.
        t1b.clear(); t2.clear()
        _ = await host.deliverTestEvent(.dataChannelMessage(jsonData([
            "type": "SPACE_DRAG_BEGIN", "target_kind": "zone", "target_id": "z-a", "revision": "1"
        ])), id: m1.deviceId, nonce: "n1b")
        let tok2 = parseMsgs(t1b).first?["token"] as? String ?? ""
        t1b.clear()
        let nonMoveOp = try signZone(m1, id: "ab-ren", kind: .renameZone(zoneId: "z-a", baseZoneRevision: 1, title: "Sneaky"))
        _ = await host.deliverTestEvent(.dataChannelMessage(zoneCmdFrame(nonMoveOp, dragToken: tok2)), id: m1.deviceId, nonce: "n1b")
        let nmMsgs = parseMsgs(t1b)
        await check(nmMsgs.count == 2 && nmMsgs[0]["status"] as? String == "released" && nmMsgs[1]["status"] as? String == "denied",
                    "non-move SPACE_ZONE_COMMAND with drag_token releases lease and denies")
        await check(try store.loadSpaceDocument(spaceId: spId)! == beforeLock, "token abuse leaves document unchanged")

        // 2d. Same-ID free card "same-id" and zone "same-id" drag simultaneously; legacy subscriber sees ONLY free card.
        t1b.clear(); t2.clear(); tLegacy.clear()
        _ = await host.deliverTestEvent(.dataChannelMessage(jsonData([
            "type": "SPACE_DRAG_BEGIN", "item_id": "same-id", "revision": "1"
        ])), id: m1.deviceId, nonce: "n1b")
        _ = await host.deliverTestEvent(.dataChannelMessage(jsonData([
            "type": "SPACE_DRAG_BEGIN", "target_kind": "zone", "target_id": "same-id", "revision": "1"
        ])), id: m2.deviceId, nonce: "n2")
        let freeTok = parseMsgs(t1b).first?["token"] as? String ?? ""
        let sameZoneTok = parseMsgs(t2).first { $0["target_kind"] as? String == "zone" }?["token"] as? String ?? ""
        let legMsgs = parseMsgs(tLegacy)
        await check(!freeTok.isEmpty && freeTok != "0" && !sameZoneTok.isEmpty && sameZoneTok != "0" && freeTok != sameZoneTok,
                    "same-id free card and zone drag concurrently with distinct tokens")
        await check(legMsgs.count == 1 && legMsgs[0]["item_id"] as? String == "same-id" && legMsgs[0]["target_kind"] == nil,
                    "legacy subscriber receives only free-card same-id grant, zero zone events")

        t1b.clear(); t2.clear(); tLegacy.clear()
        _ = await host.deliverTestEvent(.dataChannelMessage(jsonData(["type": "SPACE_DRAG_SUBSCRIBE"])),
                                        id: m2.deviceId, nonce: "n2")
        let downgrade = parseMsgs(t1b)
        await check(downgrade.count == 1 && downgrade.first?["status"] as? String == "released" &&
                    downgrade.first?["token"] as? String == sameZoneTok,
                    "downgrading the owner subscription releases its zone immediately")
        await check(parseMsgs(t2).isEmpty && parseMsgs(tLegacy).isEmpty,
                    "legacy subscribers receive no extended release on downgrade")

        // 2e. Legacy host compatibility: guest without zone_drag_version sends legacy subscribe and rejects zone drag locally.
        let secret = P2PCrypto.base64UrlEncode(Data(repeating: 0x44, count: 32))
        let guestInvite = try SharedSpaceInviteLink.parse("http://127.0.0.1:8080/space/\(sid)?i=leginv#\(secret)")
        let legacyGuest = try SharedSpaceGuestSession(link: guestInvite, name: "LegacyHostGuest", pin: "0429")
        final class LocalMockTransport: SpaceCursorTransport, @unchecked Sendable {
            let events: AsyncStream<P2PTransportEvent>
            private let cont: AsyncStream<P2PTransportEvent>.Continuation
            let cursorMessages: AsyncStream<Data>
            private let cursorCont: AsyncStream<Data>.Continuation
            private let lock = NSLock()
            private var open = true
            private var sent: [Data] = []
            var cursorOpen: Bool { true }
            init() {
                var c: AsyncStream<P2PTransportEvent>.Continuation!
                self.events = AsyncStream { c = $0 }
                self.cont = c
                var cc: AsyncStream<Data>.Continuation!
                self.cursorMessages = AsyncStream { cc = $0 }
                self.cursorCont = cc
            }
            var isOpen: Bool { lock.withLock { open } }
            var bufferedAmount: Int { 0 }
            var negotiatedMaxMessageSize: Int { 65_536 }
            var localSDP: String? { nil }
            var remoteSDP: String? { nil }
            var selectedRoute: P2PTransportRoute? { nil }
            func startOffer(channelLabel: String) throws {}
            func setRemoteDescription(sdp: String, type: String) throws {}
            func addRemoteCandidate(candidate: String, sdpMid: String?) throws {}
            func setBufferedAmountLowThreshold(_ bytes: Int) {}
            func waitForDrain(timeoutSeconds: TimeInterval) async {}
            func enableCursorChannel(initiator: Bool) throws {}
            func sendCursor(_ data: Data) -> Bool { true }
            func send(_ data: Data) throws { lock.withLock { sent.append(data) } }
            func close() {
                lock.withLock { open = false }
                cont.finish()
                cursorCont.finish()
            }
            func deliver(_ data: Data) { cont.yield(.dataChannelMessage(data)) }
            func popSent() -> [Data] { lock.withLock { let r = sent; sent.removeAll(); return r } }
        }
        let lgt = LocalMockTransport()
        let lgRun = Task { try? await legacyGuest.runCatalogForTesting(role: .member, transport: lgt) }
        defer { Task { await legacyGuest.stop() }; lgRun.cancel() }
        for _ in 0..<50 where lgt.popSent().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        lgt.deliver(jsonData([
            "type": "SPACE_CATALOG_SNAPSHOT", "catalog_version": 2, "space_id": sid,
            "revision": "1", "access_generation": "7", "offset": 0,
            "space": ["title": "OldHost", "preferred_view": "board"],
            "zones": [["zone_id": "oz", "title": "OZ", "revision": "1",
                       "board_x": 0.0, "board_y": 0.0, "board_width": 200.0, "board_height": 150.0, "board_z_index": 0]],
            "items": [["item_id": "oc", "author_device_id": "h", "kind": "note", "title": "OC",
                       "zone_id": "oz", "item_revision": "1", "access_generation": "7",
                       "board_x": 10.0, "board_y": 10.0, "board_width": 100.0, "board_height": 60.0, "board_z_index": 1]],
            "zone_commands_version": 1, "cursor_version": 1, "drag_version": 1,
        ]))
        for _ in 0..<50 where !(await legacyGuest.canSendZoneCommands()) { try await Task.sleep(for: .milliseconds(5)) }
        let subFrames = lgt.popSent().compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        await check(subFrames.count == 1 && subFrames[0]["type"] as? String == "SPACE_DRAG_SUBSCRIBE"
                    && subFrames[0]["zone_drag_version"] == nil,
                    "guest connected to host without zone_drag_version sends legacy subscribe")
        let fakeZone = SharedSpaceGuestSession.CatalogZone(zoneId: "oz", title: "OZ", revision: "1",
                                                           boardX: 0, boardY: 0, boardWidth: 200, boardHeight: 150, boardZIndex: 0)
        do {
            try await legacyGuest.beginZoneDrag(fakeZone)
            await check(false, "beginZoneDrag must throw against legacy host")
        } catch {
            await check(lgt.popSent().isEmpty, "beginZoneDrag rejected locally without sending frame to legacy host")
        }
        await legacyGuest.stop()

        // 3. S3.2j Organizer drag DEBUG tests (0 guests, first guest sync survival, contention,
        //    local events, grant-failure ordering, stale rev/conflict, reopen token floor, moveItemOnBoard guard).
        do {
            let orgDir = FileManager.default.temporaryDirectory.appendingPathComponent("dd-org-drag-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: orgDir) }
            try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
            let orgKeys = InMemorySharedSpaceKeyStore()
            let orgStore = try SharedSpaceStore(directoryURL: orgDir)
            let orgAccess = SharedSpaceAccessController(store: orgStore)
            let orgSync = SharedSpaceSyncEngine(store: orgStore, access: orgAccess)
            let orgId = try SharedSpaceDeviceIdentity.loadOrCreate(using: orgKeys)
            let guestA = SharedSpaceDeviceIdentity()
            let guestB = SharedSpaceDeviceIdentity()
            let baseMs = Int64(Date().timeIntervalSince1970 * 1000)

            let createdOrg = try orgAccess.createSpace(
                title: "OrgDrag", mode: .board, organizerIdentity: orgId,
                organizerDisplayName: "Org", nowMs: baseMs
            )
            let orgSpaceId = createdOrg.document.space.spaceId
            let orgInv = createdOrg.inviteLink
            for (g, name) in [(guestA, "GuestA"), (guestB, "GuestB")] {
                _ = try orgAccess.submitJoinRequest(
                    spaceId: orgSpaceId, inviteId: orgInv.inviteId,
                    providedSecretHashHex: orgInv.inviteSecretHashHex,
                    deviceId: g.deviceId, publicKeyB64: g.publicKeyB64,
                    displayName: name, isTemporaryGuest: false, nowMs: baseMs
                )
                _ = try orgAccess.admitPendingMember(
                    spaceId: orgSpaceId, actorDeviceId: orgId.deviceId,
                    targetDeviceId: g.deviceId, assignedRole: .member, nowMs: baseMs
                )
            }
            // Seed zone, child card, loose card authored by guestA, and same-id pair.
            var od = try orgStore.loadSpaceDocument(spaceId: orgSpaceId)!.migratedToCanvas()
            od.canvas!.zones = [
                SpaceCanvasZone(zoneId: "oz", title: "OrgZone", authorDeviceId: orgId.deviceId, revision: 1,
                                boardPosition: .init(x: 100, y: 100, width: 400, height: 260, zIndex: 1)),
                SpaceCanvasZone(zoneId: "same-id", title: "SameZone", authorDeviceId: orgId.deviceId, revision: 1,
                                boardPosition: .init(x: 700, y: 100, width: 200, height: 150, zIndex: 2)),
            ]
            od.items = [
                SpaceItem(itemId: "child-1", spaceId: orgSpaceId, kind: .note, authorDeviceId: orgId.deviceId,
                          title: "Child1", noteText: "C1",
                          boardPosition: .init(x: 20.5, y: 30.25, width: 160, height: 80, zIndex: 3),
                          zoneId: "oz", revision: 1, createdAtMs: baseMs, updatedAtMs: baseMs, deleted: false),
                SpaceItem(itemId: "child-2", spaceId: orgSpaceId, kind: .note, authorDeviceId: orgId.deviceId,
                          title: "Child2", noteText: "C2",
                          boardPosition: .init(x: 200.0, y: 40.0, width: 160, height: 80, zIndex: 4),
                          zoneId: "oz", revision: 1, createdAtMs: baseMs, updatedAtMs: baseMs, deleted: false),
                SpaceItem(itemId: "guest-card", spaceId: orgSpaceId, kind: .note, authorDeviceId: guestA.deviceId,
                          title: "GuestCard", noteText: "From Guest",
                          boardPosition: .init(x: 500, y: 300, width: 190, height: 95, zIndex: 9),
                          zoneId: nil, revision: 1, createdAtMs: baseMs, updatedAtMs: baseMs, deleted: false),
                SpaceItem(itemId: "same-id", spaceId: orgSpaceId, kind: .note, authorDeviceId: orgId.deviceId,
                          title: "SameCard", noteText: "Same",
                          boardPosition: .init(x: 700, y: 350, width: 150, height: 80, zIndex: 5),
                          zoneId: nil, revision: 1, createdAtMs: baseMs, updatedAtMs: baseMs, deleted: false),
            ]
            od.space.catalogRevision += 1
            try orgStore.saveSpaceDocument(od)

            final class EventRecorder: @unchecked Sendable {
                private let lock = NSLock()
                private var events: [SharedSpaceHostSession.DragEvent] = []
                func append(_ e: SharedSpaceHostSession.DragEvent) { lock.withLock { events.append(e) } }
                func all() -> [SharedSpaceHostSession.DragEvent] { lock.withLock { events } }
                func clear() { lock.withLock { events.removeAll() } }
            }

            final class OrgCursorTransport: P2PDataChannelTransport, SpaceCursorTransport, @unchecked Sendable {
                let events: AsyncStream<P2PTransportEvent>
                let cursorMessages: AsyncStream<Data>
                private let cont: AsyncStream<P2PTransportEvent>.Continuation
                private let cursorCont: AsyncStream<Data>.Continuation
                private let lock = NSLock()
                private var open = true
                private var sent: [Data] = []
                private var sentCursors: [Data] = []
                var failNextSend = false
                init() {
                    var c: AsyncStream<P2PTransportEvent>.Continuation!
                    events = AsyncStream { c = $0 }
                    cont = c
                    var cc: AsyncStream<Data>.Continuation!
                    cursorMessages = AsyncStream { cc = $0 }
                    cursorCont = cc
                }
                var isOpen: Bool { lock.withLock { open } }
                var cursorOpen: Bool { lock.withLock { open } }
                var bufferedAmount: Int { 0 }
                var negotiatedMaxMessageSize: Int { 65_536 }
                var localSDP: String? { nil }
                var remoteSDP: String? { nil }
                var selectedRoute: P2PTransportRoute? { nil }
                func startOffer(channelLabel: String) throws {}
                func setRemoteDescription(sdp: String, type: String) throws {}
                func addRemoteCandidate(candidate: String, sdpMid: String?) throws {}
                func setBufferedAmountLowThreshold(_ bytes: Int) {}
                func waitForDrain(timeoutSeconds: TimeInterval) async {}
                func enableCursorChannel(initiator: Bool) throws {}
                func sendCursor(_ data: Data) -> Bool {
                    lock.withLock { guard open else { return false }; sentCursors.append(data); return true }
                }
                func send(_ data: Data) throws {
                    let shouldFail = lock.withLock { () -> Bool in
                        if !open { return true }
                        if failNextSend { failNextSend = false; return true }
                        sent.append(data)
                        return false
                    }
                    if shouldFail { throw SharedSpaceHostSession.Failure.invalidMessage }
                }
                func close() {
                    lock.withLock { open = false }
                    cont.finish()
                    cursorCont.finish()
                }
                func popSent() -> [[String: Any]] {
                    lock.withLock {
                        let out = sent.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                        sent.removeAll()
                        return out
                    }
                }
                func popCursors() -> [[String: Any]] {
                    lock.withLock {
                        let out = sentCursors.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                        sentCursors.removeAll()
                        return out
                    }
                }
            }

            let recorder = EventRecorder()
            let orgHost = SharedSpaceHostSession.makeForTesting(
                invite: orgInv, organizer: orgId.deviceId, access: orgAccess, identity: orgId
            )
            await orgHost.setDragHandler { recorder.append($0) }

            // 3a. 0-guest zone drag, preview rate limit, zero-drift child display, cancel, stale begin denied.
            await check(await orgHost.beginOrganizerZoneDrag(zoneId: "oz", revision: 99) == nil,
                        "organizer stale zone revision denied")
            let zTok0 = await orgHost.beginOrganizerZoneDrag(zoneId: "oz", revision: 1)
            await check(zTok0 != nil, "organizer grabs zone with 0 guests")
            if let zTok0 {
                await check(await orgHost.previewOrganizerDrag(token: zTok0, point: .init(x: 200.5, y: 150.25)),
                            "organizer preview succeeds with 0 guests")
                await check(!(await orgHost.previewOrganizerDrag(token: zTok0, point: .init(x: 201, y: 151))),
                            "organizer preview rate limited at 50ms")
                let childDisp = await orgHost.displayPosition(forItem: "child-1", in: od)
                await check(childDisp?.x == 200.5 + 20.5 && childDisp?.y == 150.25 + 30.25,
                            "organizer derived child position matches confirmed offset without drift")
                await check(try orgStore.loadSpaceDocument(spaceId: orgSpaceId)! == od,
                            "document unchanged during organizer zone drag preview")
                // First guest connects and syncs v2 while organizer holds drag (same generation).
                let tA = OrgCursorTransport()
                let tB = OrgCursorTransport()
                await orgHost.attachTestChannel(id: guestA.deviceId, nonce: "oa", transport: tA,
                                                verified: true, verifiedKey: guestA.publicKeyB64, catalogVersion: 2)
                _ = await orgHost.deliverTestEvent(
                    .dataChannelMessage(jsonData(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2])),
                    id: guestA.deviceId, nonce: "oa"
                )
                _ = await orgHost.deliverTestEvent(
                    .dataChannelMessage(jsonData(["type": "SPACE_DRAG_SUBSCRIBE", "zone_drag_version": 1])),
                    id: guestA.deviceId, nonce: "oa"
                )
                let activeAfterSync = await orgHost.activeDrags()
                await check(activeAfterSync.count == 1 && activeAfterSync[0].token == zTok0,
                            "first guest initial v2 sync does not drop active organizer drag")
                // Guest tries to grab child of organizer-held zone -> denied.
                _ = tA.popSent()
                _ = await orgHost.deliverTestEvent(
                    .dataChannelMessage(jsonData([
                        "type": "SPACE_DRAG_BEGIN", "target_kind": "card", "target_id": "child-1",
                        "revision": "1", "zone_id": "oz", "zone_revision": "1"
                    ])),
                    id: guestA.deviceId, nonce: "oa"
                )
                let deniedMsgs = tA.popSent()
                await check(deniedMsgs.first?["status"] as? String == "denied" && deniedMsgs.first?["token"] as? String == "0",
                            "guest cannot steal child of organizer-held zone")
                // Wait 60ms so organizer preview reaches guestA.
                try await Task.sleep(for: .milliseconds(60))
                _ = tA.popCursors()
                await check(await orgHost.previewOrganizerDrag(token: zTok0, point: .init(x: 240, y: 180)),
                            "organizer preview relayed to guest after first sync")
                let relayed = tA.popCursors()
                await check(relayed.count == 1 && relayed[0]["type"] as? String == "SPACE_DRAG_PREVIEW"
                            && relayed[0]["token"] as? String == zTok0,
                            "guest receives organizer preview frame")
                await check(await orgHost.cancelOrganizerDrag(token: zTok0), "organizer cancels zone drag")
                let relMsgs = tA.popSent()
                await check(relMsgs.first?["status"] as? String == "released" && relMsgs.first?["token"] as? String == zTok0,
                            "guest receives released on organizer cancel")
                await check(try orgStore.loadSpaceDocument(spaceId: orgSpaceId)! == od,
                            "cancelled organizer drag leaves document unchanged")

                // 3b. Organizer moves guest-authored loose card preserving author, size, and zIndex.
                await check(await orgHost.beginOrganizerDrag(itemId: "guest-card", revision: 1) != nil,
                            "organizer can grab guest-authored loose card")
                let gcTok = (await orgHost.activeDrags()).first?.token ?? ""
                let finGC = await orgHost.finishOrganizerDrag(
                    token: gcTok, itemId: "guest-card", revision: 1, point: .init(x: 612.5, y: -44.25)
                )
                await check(finGC.status == .applied && finGC.revision != nil, "organizer loose-card finish applied")
                let afterGC = try orgStore.loadSpaceDocument(spaceId: orgSpaceId)!
                let movedGC = afterGC.items.first { $0.itemId == "guest-card" }!
                await check(movedGC.authorDeviceId == guestA.deviceId
                            && movedGC.boardPosition?.x == 612.5 && movedGC.boardPosition?.y == -44.25
                            && movedGC.boardPosition?.width == 190 && movedGC.boardPosition?.height == 95
                            && movedGC.boardPosition?.zIndex == 9,
                            "organizer move preserves guest author, size, and zIndex")

                // 3c. Grant failure ordering: guestA fails to send granted -> guestB sees granted before released.
                await orgHost.attachTestChannel(id: guestB.deviceId, nonce: "ob", transport: tB,
                                                verified: true, verifiedKey: guestB.publicKeyB64, catalogVersion: 2)
                _ = await orgHost.deliverTestEvent(
                    .dataChannelMessage(jsonData(["type": "SPACE_SYNC_REQUEST", "catalog_version": 2])),
                    id: guestB.deviceId, nonce: "ob"
                )
                _ = await orgHost.deliverTestEvent(
                    .dataChannelMessage(jsonData(["type": "SPACE_DRAG_SUBSCRIBE", "zone_drag_version": 1])),
                    id: guestB.deviceId, nonce: "ob"
                )
                _ = tB.popSent()
                recorder.clear()
                tA.failNextSend = true
                _ = await orgHost.deliverTestEvent(
                    .dataChannelMessage(jsonData(["type": "SPACE_DRAG_BEGIN", "item_id": "same-id", "revision": "1"])),
                    id: guestA.deviceId, nonce: "oa"
                )
                let bMsgs = tB.popSent()
                await check(bMsgs.count == 2 && bMsgs[0]["status"] as? String == "granted" && bMsgs[1]["status"] as? String == "released",
                            "observer sees granted before released when owner channel fails")
                let recOrder = recorder.all().map(\.status)
                await check(recOrder.count >= 2 && recOrder[0] == "granted" && recOrder[1] == "released",
                            "organizer dragHandler sees granted before released")

                // 3d. Reopen token floor: new host session issues strictly higher token and rejects old token.
                let lastTok = UInt64(gcTok)!
                await orgHost.stop()
                let reopenedHost = SharedSpaceHostSession.makeForTesting(
                    invite: orgInv, organizer: orgId.deviceId, access: orgAccess, identity: orgId
                )
                let newTok = await reopenedHost.beginOrganizerZoneDrag(zoneId: "oz", revision: 1) ?? "0"
                await check(UInt64(newTok)! > lastTok, "reopened host never reuses old drag token")
                let oldFin = await reopenedHost.finishOrganizerZoneDrag(
                    token: gcTok, zoneId: "oz", revision: 1, point: .init(x: 1, y: 2)
                )
                await check(oldFin.status == .denied, "old token rejected after reopen")
                await reopenedHost.stop()

                // 3e. S5 host Arrange is excluded while an organizer drag is active, then
                //     publishes one catalog revision and rejects the previous revision.
                let arrangeCreated = try orgAccess.createSpace(
                    title: "OrgArrange", mode: .board, organizerIdentity: orgId,
                    organizerDisplayName: "Org", nowMs: baseMs + 1_000
                )
                let arrangeSpaceId = arrangeCreated.document.space.spaceId
                var arrangeDoc = try orgStore.loadSpaceDocument(spaceId: arrangeSpaceId)!.migratedToCanvas()
                arrangeDoc.canvas!.zones = [
                    SpaceCanvasZone(zoneId: "arrange-zone", title: "ArrangeZone", authorDeviceId: orgId.deviceId,
                                    revision: 1, boardPosition: .init(x: 300, y: 200, width: 400, height: 260, zIndex: 2)),
                ]
                arrangeDoc.items = [
                    SpaceItem(itemId: "arrange-card", spaceId: arrangeSpaceId, kind: .note,
                              authorDeviceId: orgId.deviceId, title: "ArrangeCard", noteText: "Arrange",
                              boardPosition: .init(x: 700, y: 500, width: 180, height: 90, zIndex: 1),
                              zoneId: nil, revision: 1, createdAtMs: baseMs + 1_000,
                              updatedAtMs: baseMs + 1_000, deleted: false),
                ]
                arrangeDoc.space.catalogRevision += 1
                try orgStore.saveSpaceDocument(arrangeDoc)
                let arrangeHost = SharedSpaceHostSession.makeForTesting(
                    invite: arrangeCreated.inviteLink, organizer: orgId.deviceId,
                    access: orgAccess, identity: orgId
                )
                let arrangeBaseRevision = arrangeDoc.space.catalogRevision
                let arrangeDrag = await arrangeHost.beginOrganizerDrag(itemId: "arrange-card", revision: 1)
                await check(arrangeDrag != nil, "Arrange regression acquires a card drag")
                do {
                    _ = try await arrangeHost.arrangeCanvas(expectedRevision: arrangeBaseRevision, nowMs: baseMs + 1_001)
                    await check(false, "host Arrange rejects an active drag")
                } catch {
                    await check(String(describing: error).contains("active drag"),
                                "host Arrange reports active drag admission failure")
                }
                if let arrangeDrag {
                    await check(await arrangeHost.cancelOrganizerDrag(token: arrangeDrag),
                                "Arrange regression releases the active card drag")
                }
                do {
                    let plan = try await arrangeHost.arrangeCanvas(expectedRevision: arrangeBaseRevision, nowMs: baseMs + 1_002)
                    let arrangedDoc = try orgStore.loadSpaceDocument(spaceId: arrangeSpaceId)!
                    let movedCard = arrangedDoc.items.first { $0.itemId == "arrange-card" }
                    await check(plan.baseCatalogRevision == arrangeBaseRevision
                                && arrangedDoc.space.catalogRevision == arrangeBaseRevision + 1
                                && movedCard?.boardPosition?.x == 40
                                && movedCard?.boardPosition?.y == 40,
                                "host Arrange succeeds after release and publishes updated catalog revision")
                } catch {
                    await check(false, "host Arrange succeeds after release: \(error)")
                }
                do {
                    _ = try await arrangeHost.arrangeCanvas(expectedRevision: arrangeBaseRevision, nowMs: baseMs + 1_003)
                    await check(false, "host Arrange rejects the stale catalog revision")
                } catch {
                    await check(String(describing: error).contains("stale arrangement"),
                                "host Arrange rejects the stale catalog revision")
                }
                await arrangeHost.stop()

                // 3f. SharedSpacesManager.moveItemOnBoard blocked during active host session, works offline.
                let guardHost = SharedSpaceHostSession.makeForTesting(
                    invite: orgInv, organizer: orgId.deviceId, access: orgAccess, identity: orgId
                )
                let revBeforeBypass = try orgStore.loadSpaceDocument(spaceId: orgSpaceId)!.space.catalogRevision
                let bypassBlocked = await MainActor.run { () -> Bool in
                    let mgr = SharedSpacesManager(storeDirectoryURL: orgDir, keyStore: orgKeys)
                    mgr.reloadFromStore(nowMs: baseMs)
                    mgr.attachTestHost(guardHost, spaceId: orgSpaceId)
                    do {
                        try mgr.moveItemOnBoard(spaceId: orgSpaceId, itemId: "same-id",
                                                position: .init(x: 999, y: 999, width: 150, height: 80, zIndex: 5),
                                                nowMs: baseMs)
                        return false
                    } catch {
                        return true
                    }
                }
                await check(bypassBlocked, "moveItemOnBoard blocked while host session is active")
                await check(try orgStore.loadSpaceDocument(spaceId: orgSpaceId)!.space.catalogRevision == revBeforeBypass,
                            "blocked moveItemOnBoard leaves store unchanged")
                await guardHost.stop()
                try await MainActor.run {
                    let mgr = SharedSpacesManager(storeDirectoryURL: orgDir, keyStore: orgKeys)
                    mgr.reloadFromStore(nowMs: baseMs)
                    try mgr.moveItemOnBoard(spaceId: orgSpaceId, itemId: "same-id",
                                            position: .init(x: 711, y: 366, width: 150, height: 80, zIndex: 5),
                                            nowMs: baseMs)
                }
                await check(try orgStore.loadSpaceDocument(spaceId: orgSpaceId)!.items.first { $0.itemId == "same-id" }?.boardPosition?.x == 711,
                            "moveItemOnBoard still works for local board without active host session")

                // 3f. Stale finish conflict never silently updates revision.
                let cHost = SharedSpaceHostSession.makeForTesting(
                    invite: orgInv, organizer: orgId.deviceId, access: orgAccess, identity: orgId
                )
                let ozTok = await cHost.beginOrganizerZoneDrag(zoneId: "oz", revision: 1)!
                // Concurrent external rename bumps oz revision to 2 while organizer holds drag.
                let extDoc = try orgStore.loadSpaceDocument(spaceId: orgSpaceId)!
                _ = try orgSync.applyZoneCommand(
                    spaceId: orgSpaceId, actor: orgId,
                    command: SpaceZoneCommand(opId: "op-ext-ren", spaceId: orgSpaceId,
                                              accessGeneration: extDoc.space.accessGeneration,
                                              createdAtMs: baseMs + 10,
                                              kind: .renameZone(zoneId: "oz", baseZoneRevision: 1, title: "Renamed")),
                    nowMs: baseMs + 10
                )
                let conflictRes = await cHost.finishOrganizerZoneDrag(
                    token: ozTok, zoneId: "oz", revision: 1, point: .init(x: 333, y: 444)
                )
                await check(conflictRes.status == .conflict && conflictRes.revision != nil,
                            "organizer finish returns conflict on stale revision without silent overwrite")
                let afterConflict = try orgStore.loadSpaceDocument(spaceId: orgSpaceId)!
                await check(afterConflict.canvasZone("oz")?.boardPosition.x == 100
                            && afterConflict.canvasZone("oz")?.title == "Renamed",
                            "conflicted organizer finish preserves server zone state")
                await cHost.stop()
            }
        }
        #endif
    }
}
