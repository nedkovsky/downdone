import CryptoKit
import Foundation

/// V1 control messages on the authenticated, reliable catalog channel.
/// The receiver still verifies grant signatures against its pinned organizer.
enum SpaceTransferControl: Sendable, Equatable {
    case subscribe
    case renew(transferId: String, grantId: String)
    case subscribeDirect
    case connect(transferId: String, grantId: String, peerDeviceId: String)
    case request(transferId: String, itemId: String, contentVersion: String)
    case grant(grant: SpaceTransferGrant, peerPublicKeyB64: String)
    case cancel(transferId: String)
    case ended(transferId: String, reason: String)

    static let maxFrameBytes = 8_192
    private enum WireError: Error { case invalidFrame }

    static func handles(_ type: String) -> Bool {
        type.hasPrefix("SPACE_TRANSFER_")
    }

    func encode() throws -> Data {
        var frame: [String: Any] = ["transfer_control_version": 1]
        switch self {
        case .subscribe:
            frame["type"] = "SPACE_TRANSFER_SUBSCRIBE"
        case let .renew(id, grant):
            frame["type"] = "SPACE_TRANSFER_RENEW"
            frame["transfer_id"] = id
            frame["grant_id"] = grant
        case .subscribeDirect:
            frame["type"] = "SPACE_TRANSFER_DIRECT_SUBSCRIBE"
        case let .connect(transferId, grantId, peerDeviceId):
            frame["type"] = "SPACE_TRANSFER_CONNECT"
            frame["transfer_id"] = transferId
            frame["grant_id"] = grantId
            frame["peer_device_id"] = peerDeviceId
        case let .request(transferId, itemId, version):
            frame["type"] = "SPACE_TRANSFER_REQUEST"
            frame["transfer_id"] = transferId
            frame["item_id"] = itemId
            frame["content_version"] = version
        case let .grant(grant, key):
            frame["type"] = "SPACE_TRANSFER_GRANT"
            frame["peer_public_key_b64"] = key
            frame["grant"] = [
                "grant_id": grant.grantId,
                "space_id": grant.spaceId,
                "access_generation": String(grant.accessGeneration),
                "organizer_device_id": grant.organizerDeviceId,
                "requester_device_id": grant.requesterDeviceId,
                "owner_device_id": grant.ownerDeviceId,
                "item_id": grant.itemId,
                "content_version": grant.contentVersion,
                "transfer_id": grant.transferId,
                "issued_at_ms": String(grant.issuedAtMs),
                "expires_at_ms": String(grant.expiresAtMs),
                "signature_b64": grant.signatureB64,
            ]
        case let .cancel(transferId):
            frame["type"] = "SPACE_TRANSFER_CANCEL"
            frame["transfer_id"] = transferId
        case let .ended(transferId, reason):
            frame["type"] = "SPACE_TRANSFER_ENDED"
            frame["transfer_id"] = transferId
            frame["reason"] = reason
        }
        let data = try JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys, .withoutEscapingSlashes])
        // Enforce exactly the same policy on outbound and inbound messages.
        _ = try Self.decode(data)
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxFrameBytes, !data.contains(0),
              String(data: data, encoding: .utf8) != nil,
              let frame = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              SpaceFileStatus.parseVersion1(frame["transfer_control_version"]),
              let type = frame["type"] as? String,
              fieldCount(data) == frame.count + ((frame["grant"] as? [String: Any])?.count ?? 0)
        else { throw WireError.invalidFrame }

        switch type {
        case "SPACE_TRANSFER_SUBSCRIBE" where frame.count == 2:
            return .subscribe
        case "SPACE_TRANSFER_DIRECT_SUBSCRIBE" where frame.count == 2:
            return .subscribeDirect
        case "SPACE_TRANSFER_RENEW" where frame.count == 4:
            return try .renew(transferId: identifier(frame, "transfer_id"), grantId: identifier(frame, "grant_id"))
        case "SPACE_TRANSFER_CONNECT" where frame.count == 5:
            return try .connect(transferId: identifier(frame, "transfer_id"),
                                grantId: identifier(frame, "grant_id"),
                                peerDeviceId: identifier(frame, "peer_device_id"))
        case "SPACE_TRANSFER_REQUEST" where frame.count == 5:
            return try .request(transferId: identifier(frame, "transfer_id"),
                                itemId: identifier(frame, "item_id"),
                                contentVersion: identifier(frame, "content_version"))
        case "SPACE_TRANSFER_GRANT" where frame.count == 4:
            guard let key = frame["peer_public_key_b64"] as? String,
                  let fields = frame["grant"] as? [String: String], fields.count == 12,
                  let generation = SpaceFileStatus.parseCanonicalUInt64(fields["access_generation"]),
                  let issued = SpaceFileStatus.parseCanonicalUInt64(fields["issued_at_ms"]),
                  let expires = SpaceFileStatus.parseCanonicalUInt64(fields["expires_at_ms"]),
                  expires <= Int64.max, expires > issued,
                  expires - issued <= UInt64(SharedSpaceLimits.current.transferLeaseTTLSeconds) * 1000,
                  let signature = fields["signature_b64"]
            else { throw WireError.invalidFrame }
            _ = try P256.Signing.PublicKey(x963Representation: binary(key, bytes: 65))
            _ = try P256.Signing.ECDSASignature(rawRepresentation: binary(signature, bytes: 64))
            let grant = try SpaceTransferGrant(
                grantId: identifier(fields, "grant_id"),
                spaceId: identifier(fields, "space_id"),
                accessGeneration: generation,
                organizerDeviceId: identifier(fields, "organizer_device_id"),
                requesterDeviceId: identifier(fields, "requester_device_id"),
                ownerDeviceId: identifier(fields, "owner_device_id"),
                itemId: identifier(fields, "item_id"),
                contentVersion: identifier(fields, "content_version"),
                transferId: identifier(fields, "transfer_id"),
                issuedAtMs: Int64(issued),
                expiresAtMs: Int64(expires),
                signatureB64: signature
            )
            guard grant.ownerDeviceId != grant.requesterDeviceId else { throw WireError.invalidFrame }
            return .grant(grant: grant, peerPublicKeyB64: key)
        case "SPACE_TRANSFER_CANCEL" where frame.count == 3:
            return try .cancel(transferId: identifier(frame, "transfer_id"))
        case "SPACE_TRANSFER_ENDED" where frame.count == 4:
            guard let reason = frame["reason"] as? String,
                  ["denied", "cancelled", "expired", "unavailable", "disconnected", "revoked"].contains(reason)
            else { throw WireError.invalidFrame }
            return try .ended(transferId: identifier(frame, "transfer_id"), reason: reason)
        default:
            throw WireError.invalidFrame
        }
    }

    private static func identifier(_ fields: [String: Any], _ name: String) throws -> String {
        guard let value = fields[name] as? String,
              SpaceFileStatus.isValidIdentifier(value, maxBytes: name == "content_version" ? 256 : 128),
              !value.contains("/"), !value.contains("\\"), value != ".", value != ".."
        else { throw WireError.invalidFrame }
        return value
    }

    private static func binary(_ text: String, bytes: Int) throws -> Data {
        let data = try P2PCrypto.base64UrlDecode(text)
        guard data.count == bytes, P2PCrypto.base64UrlEncode(data) == text else {
            throw WireError.invalidFrame
        }
        return data
    }

    // JSONSerialization collapses duplicate keys. Count separators outside strings
    // in the already parsed JSON so a repeated field cannot bypass the whitelist.
    private static func fieldCount(_ data: Data) -> Int {
        var inString = false, escaped = false, count = 0
        for byte in data {
            if escaped { escaped = false }
            else if byte == 92 { escaped = true }
            else if byte == 34 { inString.toggle() }
            else if !inString && byte == 58 { count += 1 }
        }
        return count
    }
}

extension SpaceTransferGrant {
    var renewalTime: Int64 {
        // Background Chromium tabs may coalesce timers to whole seconds.
        let lifetime = expiresAtMs - issuedAtMs
        return expiresAtMs - min(20_000, max(lifetime / 5, min(2_000, lifetime / 2)))
    }

    func scheduleRenewal(_ action: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let delay = max(0, renewalTime - Int64(Date().timeIntervalSince1970 * 1000))
        return Task {
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            await action()
        }
    }
}
