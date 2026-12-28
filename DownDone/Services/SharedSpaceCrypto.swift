import CryptoKit
import Foundation

struct StoredSpaceIdentityRecord: Codable, Equatable, Sendable {
    let deviceId: String
    let privateKeyPkcs8B64: String

    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"
        case privateKeyPkcs8B64 = "private_key_pkcs8_b64"
    }
}

struct SpaceHostCredential: Codable, Sendable {
    let origin: URL
    let spaceId: String
    let organizer: String
    let token: String

    static func slot(_ id: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data("space-host-v1:\(id)".utf8)))
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

protocol SharedSpaceKeyStore: Sendable {
    func hostCredential(_ spaceId: String) throws -> SpaceHostCredential?
    func storeHostCredential(_ value: SpaceHostCredential) throws
    func loadIdentityRecord() throws -> StoredSpaceIdentityRecord?
    func saveIdentityRecord(_ record: StoredSpaceIdentityRecord) throws
    func deleteIdentityRecord() throws
}

final class KeychainSharedSpaceKeyStore: SharedSpaceKeyStore, @unchecked Sendable {
    private static let fixedSlotID = UUID(uuidString: "7D8E9A10-5B4C-4D3E-8F1A-000000000001")!
    private let keychain: KeychainStore

    init(service: String = "com.downdone.shared-spaces.identity.v1") {
        self.keychain = KeychainStore(service: service, legacyService: nil)
    }

    func hostCredential(_ spaceId: String) throws -> SpaceHostCredential? {
        guard let raw = try keychain.readToken(for: SpaceHostCredential.slot(spaceId)) else { return nil }
        return try JSONDecoder().decode(SpaceHostCredential.self, from: Data(raw.utf8))
    }

    func storeHostCredential(_ value: SpaceHostCredential) throws {
        let raw = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        try keychain.saveToken(raw, for: SpaceHostCredential.slot(value.spaceId))
    }

    func loadIdentityRecord() throws -> StoredSpaceIdentityRecord? {
        guard let json = try keychain.readToken(for: Self.fixedSlotID),
              let data = json.data(using: .utf8) else {
            return nil
        }
        return try JSONDecoder().decode(StoredSpaceIdentityRecord.self, from: data)
    }

    func saveIdentityRecord(_ record: StoredSpaceIdentityRecord) throws {
        let data = try JSONEncoder().encode(record)
        guard let json = String(data: data, encoding: .utf8) else {
            throw SharedSpaceCryptoError.encodingFailed
        }
        try keychain.saveToken(json, for: Self.fixedSlotID)
    }

    func deleteIdentityRecord() throws {
        try keychain.deleteToken(for: Self.fixedSlotID)
    }
}

final class InMemorySharedSpaceKeyStore: SharedSpaceKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: StoredSpaceIdentityRecord?

    init(initialRecord: StoredSpaceIdentityRecord? = nil) {
        self.stored = initialRecord
    }

    private var hosts: [String: SpaceHostCredential] = [:]

    func hostCredential(_ spaceId: String) -> SpaceHostCredential? {
        lock.lock()
        defer { lock.unlock() }
        return hosts[spaceId]
    }

    func storeHostCredential(_ value: SpaceHostCredential) {
        lock.lock()
        defer { lock.unlock() }
        hosts[value.spaceId] = value
    }

    func loadIdentityRecord() throws -> StoredSpaceIdentityRecord? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func saveIdentityRecord(_ record: StoredSpaceIdentityRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        stored = record
    }

    func deleteIdentityRecord() throws {
        lock.lock()
        defer { lock.unlock() }
        stored = nil
    }
}

enum SharedSpaceCryptoError: Error, Equatable, Sendable {
    case encodingFailed
    case invalidPublicKey
    case invalidSignature
    case expiredGrant
    case leaseTooLong(actualMs: Int64, maxMs: Int64)
    case wrongSpace
    case staleAccessGeneration(expected: UInt64, actual: UInt64)
    case wrongOwner
    case wrongTransferContext
    case wrongRequester
    case wrongItem
    case wrongContentVersion
    case grantReplayDetected(grantId: String)
}

struct SharedSpaceDeviceIdentity: Sendable {
    let deviceId: String
    let privateKey: P256.Signing.PrivateKey

    var publicKeyBytes: Data {
        privateKey.publicKey.x963Representation
    }

    var publicKeyB64: String {
        P2PCrypto.base64UrlEncode(publicKeyBytes)
    }

    init(deviceId: String = UUID().uuidString.lowercased(), privateKey: P256.Signing.PrivateKey = P256.Signing.PrivateKey()) {
        self.deviceId = deviceId
        self.privateKey = privateKey
    }

    init(record: StoredSpaceIdentityRecord) throws {
        try SharedSpaceValidator.validateIdentifier(record.deviceId, field: "device_id")
        let pkcs8Data = try P2PCrypto.base64UrlDecode(record.privateKeyPkcs8B64)
        self.deviceId = record.deviceId
        self.privateKey = try P256.Signing.PrivateKey(derRepresentation: pkcs8Data)
    }

    func toRecord() -> StoredSpaceIdentityRecord {
        StoredSpaceIdentityRecord(
            deviceId: deviceId,
            privateKeyPkcs8B64: P2PCrypto.base64UrlEncode(privateKey.derRepresentation)
        )
    }

    static func loadOrCreate(using store: SharedSpaceKeyStore) throws -> SharedSpaceDeviceIdentity {
        if let existing = try store.loadIdentityRecord() {
            return try SharedSpaceDeviceIdentity(record: existing)
        }
        let fresh = SharedSpaceDeviceIdentity()
        try store.saveIdentityRecord(fresh.toRecord())
        return fresh
    }

    func sign(data: Data) throws -> String {
        let sig = try privateKey.signature(for: data)
        return P2PCrypto.base64UrlEncode(sig.rawRepresentation)
    }

    func signTransferGrant(_ grant: SpaceTransferGrant) throws -> SpaceTransferGrant {
        var signed = grant
        let message = try SharedSpaceCrypto.canonicalGrantBytes(signed)
        signed.signatureB64 = try sign(data: message)
        return signed
    }

    func signOperation(_ operation: SpaceOperation) throws -> SpaceOperation {
        var signed = operation
        let message = try SharedSpaceCrypto.canonicalOperationBytes(signed)
        signed.signatureB64 = try sign(data: message)
        return signed
    }
}

enum SharedSpaceCrypto {
    private static let grantDomain = Data("DownDone-Space-Grant-v1\0".utf8)
    private static let operationDomain = Data("DownDone-Space-Op-v1\0".utf8)

    static func canonicalGrantBytes(_ grant: SpaceTransferGrant) throws -> Data {
        try SharedSpaceValidator.validateIdentifier(grant.grantId, field: "grant_id")
        try SharedSpaceValidator.validateIdentifier(grant.spaceId, field: "space_id")
        try SharedSpaceValidator.validateIdentifier(grant.organizerDeviceId, field: "organizer_device_id")
        try SharedSpaceValidator.validateIdentifier(grant.requesterDeviceId, field: "requester_device_id")
        try SharedSpaceValidator.validateIdentifier(grant.ownerDeviceId, field: "owner_device_id")
        try SharedSpaceValidator.validateIdentifier(grant.itemId, field: "item_id")
        try SharedSpaceValidator.validateIdentifier(grant.contentVersion, field: "content_version", maxBytes: 256)
        try SharedSpaceValidator.validateIdentifier(grant.transferId, field: "transfer_id")

        let fields = [
            grant.grantId,
            grant.spaceId,
            String(grant.accessGeneration),
            grant.organizerDeviceId,
            grant.requesterDeviceId,
            grant.ownerDeviceId,
            grant.itemId,
            grant.contentVersion,
            grant.transferId,
            String(grant.issuedAtMs),
            String(grant.expiresAtMs),
        ].joined(separator: "|")

        guard let payload = fields.data(using: .utf8) else {
            throw SharedSpaceCryptoError.encodingFailed
        }
        var out = Data()
        out.reserveCapacity(grantDomain.count + payload.count)
        out.append(grantDomain)
        out.append(payload)
        return out
    }

    static func canonicalOperationBytes(_ op: SpaceOperation) throws -> Data {
        try SharedSpaceValidator.validateIdentifier(op.opId, field: "op_id")
        try SharedSpaceValidator.validateIdentifier(op.spaceId, field: "space_id")
        try SharedSpaceValidator.validateIdentifier(op.authorDeviceId, field: "author_device_id")
        if let targetItemId = op.targetItemId, !targetItemId.isEmpty {
            try SharedSpaceValidator.validateIdentifier(targetItemId, field: "target_item_id")
        }

        guard let payloadData = op.payloadJson.data(using: .utf8) else {
            throw SharedSpaceCryptoError.encodingFailed
        }
        let payloadDigest = SHA256.hash(data: payloadData)
        let payloadHashHex = P2PCrypto.bytesToHex(Data(payloadDigest))

        let fields = [
            op.opId,
            op.spaceId,
            op.authorDeviceId,
            String(op.baseItemRevision),
            op.action.rawValue,
            op.targetItemId ?? "",
            String(op.accessGeneration),
            String(op.createdAtMs),
            payloadHashHex,
        ].joined(separator: "|")

        guard let encoded = fields.data(using: .utf8) else {
            throw SharedSpaceCryptoError.encodingFailed
        }
        var out = Data()
        out.reserveCapacity(operationDomain.count + encoded.count)
        out.append(operationDomain)
        out.append(encoded)
        return out
    }

    static func verifySignature(
        message: Data,
        signatureB64: String,
        publicKeyB64: String
    ) throws {
        let keyData: Data
        let sigData: Data
        do {
            keyData = try P2PCrypto.base64UrlDecode(publicKeyB64)
            sigData = try P2PCrypto.base64UrlDecode(signatureB64)
        } catch {
            throw SharedSpaceCryptoError.invalidSignature
        }

        let publicKey: P256.Signing.PublicKey
        do {
            publicKey = try P256.Signing.PublicKey(x963Representation: keyData)
        } catch {
            throw SharedSpaceCryptoError.invalidPublicKey
        }

        let signature: P256.Signing.ECDSASignature
        do {
            signature = try P256.Signing.ECDSASignature(rawRepresentation: sigData)
        } catch {
            throw SharedSpaceCryptoError.invalidSignature
        }

        guard publicKey.isValidSignature(signature, for: message) else {
            throw SharedSpaceCryptoError.invalidSignature
        }
    }

    static func verifyTransferGrant(
        _ grant: SpaceTransferGrant,
        organizerPublicKeyB64: String,
        expectedSpaceId: String,
        expectedAccessGeneration: UInt64,
        expectedOwnerDeviceId: String,
        expectedRequesterDeviceId: String,
        expectedItemId: String,
        expectedContentVersion: String,
        nowMs: Int64,
        limits: SharedSpaceLimits = .current
    ) throws {
        let canonical = try canonicalGrantBytes(grant)
        try verifySignature(
            message: canonical,
            signatureB64: grant.signatureB64,
            publicKeyB64: organizerPublicKeyB64
        )

        guard grant.spaceId == expectedSpaceId else {
            throw SharedSpaceCryptoError.wrongSpace
        }
        guard grant.accessGeneration == expectedAccessGeneration else {
            throw SharedSpaceCryptoError.staleAccessGeneration(
                expected: expectedAccessGeneration,
                actual: grant.accessGeneration
            )
        }
        guard grant.ownerDeviceId == expectedOwnerDeviceId else {
            throw SharedSpaceCryptoError.wrongOwner
        }
        guard grant.requesterDeviceId == expectedRequesterDeviceId else {
            throw SharedSpaceCryptoError.wrongRequester
        }
        guard grant.itemId == expectedItemId else {
            throw SharedSpaceCryptoError.wrongItem
        }
        guard grant.contentVersion == expectedContentVersion else {
            throw SharedSpaceCryptoError.wrongContentVersion
        }

        let maxLeaseSeconds = min(limits.transferLeaseTTLSeconds, SharedSpaceLimits.current.transferLeaseTTLSeconds)
        guard grant.issuedAtMs >= 0, grant.expiresAtMs > grant.issuedAtMs,
              maxLeaseSeconds > 0 else { throw SharedSpaceCryptoError.expiredGrant }
        let actualLeaseMs = grant.expiresAtMs - grant.issuedAtMs
        guard actualLeaseMs <= maxLeaseSeconds * 1000 else {
            throw SharedSpaceCryptoError.leaseTooLong(actualMs: actualLeaseMs, maxMs: maxLeaseSeconds * 1000)
        }
        guard nowMs >= grant.issuedAtMs, nowMs < grant.expiresAtMs else {
            throw SharedSpaceCryptoError.expiredGrant
        }
    }

    static func verifyOperation(
        _ op: SpaceOperation,
        authorPublicKeyB64: String
    ) throws {
        let canonical = try canonicalOperationBytes(op)
        try verifySignature(
            message: canonical,
            signatureB64: op.signatureB64,
            publicKeyB64: authorPublicKeyB64
        )
    }
}

/// Tracks consumed grant IDs per `(space_id, access_generation)` to block replay attacks.
final class SharedSpaceGrantReplayGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String: Int64] = [:]

    func redeem(_ grant: SpaceTransferGrant, nowMs: Int64) throws {
        lock.lock()
        defer { lock.unlock() }

        seen = seen.filter { $0.value >= nowMs }
        let key = "\(grant.spaceId):\(grant.accessGeneration):\(grant.grantId):\(grant.transferId)"
        if seen[key] != nil {
            throw SharedSpaceCryptoError.grantReplayDetected(grantId: grant.grantId)
        }
        seen[key] = grant.expiresAtMs
    }
}

/// Built from the authenticated peer and the current publication, never from the grant.
struct SpaceTransferContext: Sendable {
    let organizerDeviceId: String
    let organizerPublicKeyB64: String
    let spaceId: String
    let accessGeneration: UInt64
    let spaceExpiry: Int64?
    let ownerDeviceId: String
    let requesterDeviceId: String
    let itemId: String
    let contentVersion: String
    let transferId: String

    func accept(_ grant: SpaceTransferGrant, nowMs: Int64, replay: SharedSpaceGrantReplayGuard) throws {
        guard !transferId.isEmpty, !grant.grantId.isEmpty,
              grant.transferId == transferId, grant.organizerDeviceId == organizerDeviceId,
              grant.expiresAtMs <= (spaceExpiry ?? .max) else {
            throw SharedSpaceCryptoError.wrongTransferContext
        }
        try SharedSpaceCrypto.verifyTransferGrant(
            grant, organizerPublicKeyB64: organizerPublicKeyB64,
            expectedSpaceId: spaceId, expectedAccessGeneration: accessGeneration,
            expectedOwnerDeviceId: ownerDeviceId, expectedRequesterDeviceId: requesterDeviceId,
            expectedItemId: itemId, expectedContentVersion: contentVersion, nowMs: nowMs
        )
        try replay.redeem(grant, nowMs: nowMs)
    }
}
