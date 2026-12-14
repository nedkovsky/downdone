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

        if failures > 0 {
            exit(1)
        }
    }
}
