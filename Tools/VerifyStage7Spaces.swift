import CryptoKit
import Foundation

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

    static func main() throws {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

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
        try replayGuard.redeem(bundle.transferGrant, nowMs: 1_765_700_650_000)
        do {
            try replayGuard.redeem(bundle.transferGrant, nowMs: 1_765_700_650_001)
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

        if failures > 0 {
            exit(1)
        }
    }
}
