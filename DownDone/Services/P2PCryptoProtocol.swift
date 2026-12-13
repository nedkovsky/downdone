import CryptoKit
import Foundation
import Security

/// Криптографические примитивы и бинарные кодеки протокола DownDone-P2P-v1.
/// Байт-в-байт совместим с Server/signaling/public/assets/share-crypto.js.
enum P2PWire {
    static let protocolVersion: UInt8 = 0x01
    static let dataChannelLabel = "downdone-p2p-v1"

    static let modeInitial: UInt8 = 0x01
    static let modeResume: UInt8 = 0x02

    static let dirSenderToReceiver: UInt8 = 0x01
    static let dirReceiverToSender: UInt8 = 0x02

    static let msgHelloSender: UInt8 = 0x01
    static let msgHelloReceiver: UInt8 = 0x02
    static let msgAuthSender: UInt8 = 0x03
    static let msgAuthReceiver: UInt8 = 0x04
    static let msgEncryptedFrame: UInt8 = 0x10

    static let innerManifest: UInt8 = 0x20
    static let innerRequestRange: UInt8 = 0x21
    static let innerRangeAck: UInt8 = 0x22
    static let innerChunk: UInt8 = 0x23
    static let innerCreditUpdate: UInt8 = 0x24
    static let innerFileComplete: UInt8 = 0x25
    static let innerTransferCompleteAck: UInt8 = 0x26
    static let innerErrorAbort: UInt8 = 0x27
    static let innerSelectFiles: UInt8 = 0x28
    static let innerRequestThumbnail: UInt8 = 0x29
    static let innerSelectAck: UInt8 = 0x2a
    static let innerThumbnailData: UInt8 = 0x2b

    static let transcriptDomain = Data("DownDone-P2P-v1-Transcript".utf8)
    static let signalResumeDomain = Data("downdone-p2p-v1-signal-resume".utf8)
    static let signalInitialDomain = Data("downdone-p2p-v1-signal-initial".utf8)
    static let infoInitialAuth = Data("downdone-p2p-v1-auth".utf8)
    static let infoInitialPSK = Data("downdone-p2p-v1-psk".utf8)
    static let infoResumeAuth = Data("downdone-p2p-v1-resume-auth".utf8)
    static let infoResumePSK = Data("downdone-p2p-v1-resume-psk".utf8)
    static let infoAEAD = Data("downdone-p2p-v1-aead".utf8)
    static let labelSender = Data("sender".utf8)
    static let labelReceiver = Data("receiver".utf8)
}

enum P2PRole: String, Sendable {
    case sender
    case receiver
}

struct P2PHelloMessage: Equatable, Sendable {
    let type: UInt8
    let version: UInt8
    let mode: UInt8
    let publicKeyBytes: Data
    let nonce: Data
}

struct P2PChunkMessage: Equatable, Sendable {
    let fileId: UInt32
    let offset: UInt64
    let length: UInt32
    let payload: Data
}

struct P2PRequestRangePayload: Codable, Equatable, Sendable {
    let fileId: UInt32
    let offset: UInt64
    let tailHash: String?
    let creditBytes: Int
}

struct P2PRangeAckPayload: Codable, Equatable, Sendable {
    let fileId: UInt32
    let ok: Bool
    let reason: String?
    let acceptedOffset: UInt64
    let chunkSize: Int
}

struct P2PCreditUpdatePayload: Codable, Equatable, Sendable {
    let fileId: UInt32
    let grantBytes: Int
}

struct P2PFileCompletePayload: Codable, Equatable, Sendable {
    let fileId: UInt32
    let totalBytes: UInt64
    let sha256: String
}

struct P2PTransferCompleteAckPayload: Codable, Equatable, Sendable {
    let mode: String
    let verifiedFiles: [P2PVerifiedFile]
}

struct P2PErrorAbortPayload: Codable, Equatable, Sendable {
    let code: String
    let message: String
}

struct P2PSelectFilesPayload: Codable, Equatable, Sendable {
    let fileIds: [UInt32]
}

struct P2PSelectAckPayload: Codable, Equatable, Sendable {
    let ok: Bool
    let selectedCount: Int
    let totalSize: UInt64
    let reason: String?
}

struct P2PRequestThumbnailPayload: Codable, Equatable, Sendable {
    let fileId: UInt32
    let maxSide: Int?
}

struct P2PThumbnailDataMessage: Equatable, Sendable {
    let fileId: UInt32
    let ok: Bool
    let mimeType: String
    let data: Data
}

enum P2PCrypto {
    private static let b64UrlAlphabet: [UInt8] = Array(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8
    )

    private static let b64UrlLookup: [Int16] = {
        var table = [Int16](repeating: -1, count: 128)
        for (idx, ch) in b64UrlAlphabet.enumerated() {
            table[Int(ch)] = Int16(idx)
        }
        return table
    }()

    private static let hexChars: [UInt8] = Array("0123456789abcdef".utf8)

    static func randomBytes(count: Int) -> Data {
        precondition(count >= 0)
        if count == 0 { return Data() }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return Data(bytes)
    }

    static func zeroize(_ data: inout Data) {
        guard !data.isEmpty else { return }
        data.resetBytes(in: 0..<data.count)
    }

    // MARK: - Base64URL & Hex (strict parity with share-crypto.js)

    static func base64UrlEncode(_ data: Data) -> String {
        let bytes = [UInt8](data)
        let len = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity((len * 4 + 2) / 3)

        var i = 0
        while i + 2 < len {
            let n = (UInt32(bytes[i]) << 16) | (UInt32(bytes[i + 1]) << 8) | UInt32(bytes[i + 2])
            out.append(b64UrlAlphabet[Int((n >> 18) & 63)])
            out.append(b64UrlAlphabet[Int((n >> 12) & 63)])
            out.append(b64UrlAlphabet[Int((n >> 6) & 63)])
            out.append(b64UrlAlphabet[Int(n & 63)])
            i += 3
        }
        let rem = len - i
        if rem == 1 {
            let n = UInt32(bytes[i]) << 16
            out.append(b64UrlAlphabet[Int((n >> 18) & 63)])
            out.append(b64UrlAlphabet[Int((n >> 12) & 63)])
        } else if rem == 2 {
            let n = (UInt32(bytes[i]) << 16) | (UInt32(bytes[i + 1]) << 8)
            out.append(b64UrlAlphabet[Int((n >> 18) & 63)])
            out.append(b64UrlAlphabet[Int((n >> 12) & 63)])
            out.append(b64UrlAlphabet[Int((n >> 6) & 63)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func base64UrlDecode(_ str: String) throws -> Data {
        let utf8 = Array(str.utf8)
        guard !utf8.isEmpty else {
            throw P2PShareError.protocolError(L10n.t("Empty base64url string"))
        }
        let mod = utf8.count & 3
        guard mod != 1 else {
            throw P2PShareError.protocolError(L10n.t("Invalid base64url length"))
        }

        let outLen = (utf8.count * 3) / 4
        var out = [UInt8](repeating: 0, count: outLen)
        var outIdx = 0
        var i = 0

        while i + 3 < utf8.count {
            let c0 = utf8[i], c1 = utf8[i + 1], c2 = utf8[i + 2], c3 = utf8[i + 3]
            guard c0 < 128, c1 < 128, c2 < 128, c3 < 128 else {
                throw P2PShareError.protocolError(L10n.t("Invalid base64url character"))
            }
            let v0 = b64UrlLookup[Int(c0)]
            let v1 = b64UrlLookup[Int(c1)]
            let v2 = b64UrlLookup[Int(c2)]
            let v3 = b64UrlLookup[Int(c3)]
            guard v0 >= 0, v1 >= 0, v2 >= 0, v3 >= 0 else {
                throw P2PShareError.protocolError(L10n.t("Invalid base64url character"))
            }
            let n = (Int(v0) << 18) | (Int(v1) << 12) | (Int(v2) << 6) | Int(v3)
            out[outIdx] = UInt8((n >> 16) & 0xff)
            out[outIdx + 1] = UInt8((n >> 8) & 0xff)
            out[outIdx + 2] = UInt8(n & 0xff)
            outIdx += 3
            i += 4
        }

        if mod == 2 {
            let c0 = utf8[i], c1 = utf8[i + 1]
            guard c0 < 128, c1 < 128 else {
                throw P2PShareError.protocolError(L10n.t("Invalid base64url character"))
            }
            let v0 = b64UrlLookup[Int(c0)]
            let v1 = b64UrlLookup[Int(c1)]
            guard v0 >= 0, v1 >= 0, (v1 & 0x0f) == 0 else {
                throw P2PShareError.protocolError(L10n.t("Invalid base64url trailing bits"))
            }
            out[outIdx] = UInt8((Int(v0) << 2) | (Int(v1) >> 4))
        } else if mod == 3 {
            let c0 = utf8[i], c1 = utf8[i + 1], c2 = utf8[i + 2]
            guard c0 < 128, c1 < 128, c2 < 128 else {
                throw P2PShareError.protocolError(L10n.t("Invalid base64url character"))
            }
            let v0 = b64UrlLookup[Int(c0)]
            let v1 = b64UrlLookup[Int(c1)]
            let v2 = b64UrlLookup[Int(c2)]
            guard v0 >= 0, v1 >= 0, v2 >= 0, (v2 & 0x03) == 0 else {
                throw P2PShareError.protocolError(L10n.t("Invalid base64url trailing bits"))
            }
            out[outIdx] = UInt8((Int(v0) << 2) | (Int(v1) >> 4))
            out[outIdx + 1] = UInt8(((Int(v1) & 0x0f) << 4) | (Int(v2) >> 2))
        }

        return Data(out)
    }

    static func bytesToHex(_ data: Data) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(data.count * 2)
        for b in data {
            out.append(hexChars[Int(b >> 4)])
            out.append(hexChars[Int(b & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func hexToBytes(_ hex: String) throws -> Data {
        let utf8 = Array(hex.utf8)
        guard !utf8.isEmpty, (utf8.count & 1) == 0 else {
            throw P2PShareError.protocolError(L10n.t("Invalid hex string"))
        }
        var out = [UInt8](repeating: 0, count: utf8.count / 2)
        for i in 0..<out.count {
            guard let hi = hexNibble(utf8[i * 2]), let lo = hexNibble(utf8[i * 2 + 1]) else {
                throw P2PShareError.protocolError(L10n.t("Invalid character in hex string"))
            }
            out[i] = (hi << 4) | lo
        }
        return Data(out)
    }

    static func isValidHex64(_ value: String) -> Bool {
        let utf8 = Array(value.utf8)
        guard utf8.count == 64 else { return false }
        return utf8.allSatisfy { hexNibble($0) != nil }
    }

    private static func hexNibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: c - 0x30
        case 0x41...0x46: c - 0x41 + 10
        case 0x61...0x66: c - 0x61 + 10
        default: nil
        }
    }

    // MARK: - Strict DTLS Fingerprint Parser

    /// Извлекает ровно один уникальный `a=fingerprint:sha-256 <95-char colon-hex>` из SDP,
    /// нормализованный в нижний регистр `"sha-256 xx:xx:...:xx"` (ровно 103 байта UTF-8).
    /// Отклоняет 0, несколько различных, non-sha-256 и некорректно оформленные отпечатки.
    static func extractDtlsFingerprint(sdp: String) throws -> String {
        guard !sdp.isEmpty else {
            throw P2PShareError.protocolError(L10n.t("Empty SDP"))
        }

        // Разбиение строго по \r?\n (совместимо с share-crypto.js)
        let lines = sdp.components(separatedBy: "\n").map { line -> String in
            line.hasSuffix("\r") ? String(line.dropLast()) : line
        }

        var uniqueFingerprints: Set<String> = []
        for rawLine in lines {
            if !rawLine.lowercased().hasPrefix("a=fingerprint:") {
                continue
            }
            guard rawLine.hasPrefix("a=fingerprint:") else {
                throw P2PShareError.protocolError(
                    L10n.t("Invalid casing of a=fingerprint attribute in SDP")
                )
            }
            let value = String(rawLine.dropFirst("a=fingerprint:".count))
            guard let normalized = normalizeSha256Fingerprint(value) else {
                throw P2PShareError.protocolError(
                    L10n.t("Rejected invalid or non-sha-256 DTLS fingerprint in SDP")
                )
            }
            uniqueFingerprints.insert(normalized)
        }

        guard uniqueFingerprints.count == 1, let only = uniqueFingerprints.first else {
            throw P2PShareError.protocolError(
                L10n.f(
                    "Expected exactly 1 unique DTLS sha-256 fingerprint, found: %lld",
                    uniqueFingerprints.count
                )
            )
        }
        return only
    }

    private static func normalizeSha256Fingerprint(_ value: String) -> String? {
        // Формат: ^sha-256 ([0-9a-f]{2}(?::[0-9a-f]{2}){31})$ (case-insensitive)
        // Длина ровно 8 ("sha-256 ") + 95 ("xx:xx:...") = 103 ASCII символа.
        let bytes = Array(value.utf8)
        guard bytes.count == 103 else { return nil }
        let prefix = String(decoding: bytes[0..<8], as: UTF8.self).lowercased()
        guard prefix == "sha-256 " else { return nil }

        var hexOut = [UInt8]()
        hexOut.reserveCapacity(95)
        for idx in 0..<32 {
            let base = 8 + idx * 3
            guard let hi = hexNibble(bytes[base]), let lo = hexNibble(bytes[base + 1]) else {
                return nil
            }
            hexOut.append(hexChars[Int(hi)])
            hexOut.append(hexChars[Int(lo)])
            if idx < 31 {
                guard bytes[base + 2] == UInt8(ascii: ":") else { return nil }
                hexOut.append(UInt8(ascii: ":"))
            }
        }
        return "sha-256 " + String(decoding: hexOut, as: UTF8.self)
    }

    // MARK: - Signaling Proofs

    /// `resumeAuthKey = SHA-256(UTF8("downdone-p2p-v1-signal-resume") || resumeToken(32B))`
    static func deriveResumeAuthKey(resumeTokenBytes: Data) throws -> Data {
        guard resumeTokenBytes.count == 32 else {
            throw P2PShareError.protocolError(L10n.t("resumeToken must be 32 bytes long"))
        }
        return deriveSignalingKey(domain: P2PWire.signalResumeDomain, secret: resumeTokenBytes)
    }

    static func deriveInitialReceiverKey(secretBytes: Data) throws -> Data {
        guard secretBytes.count == 32 else {
            throw P2PShareError.protocolError(L10n.t("Invalid encryption key length in the link."))
        }
        return deriveSignalingKey(domain: P2PWire.signalInitialDomain, secret: secretBytes)
    }

    private static func deriveSignalingKey(domain: Data, secret: Data) -> Data {
        var input = domain
        input.append(secret)
        defer { zeroize(&input) }
        return Data(SHA256.hash(data: input))
    }

    /// `proof = hex(HMAC-SHA256(key = SHA-256(UTF8(senderToken)), data = UTF8(nonce)))`
    static func computeSignalingSenderProof(senderToken: String, nonce: String) throws -> String {
        guard !senderToken.isEmpty, !nonce.isEmpty else {
            throw P2PShareError.protocolError(L10n.t("Empty senderToken or nonce"))
        }
        var tokenHash = Data(SHA256.hash(data: Data(senderToken.utf8)))
        defer { zeroize(&tokenHash) }
        let key = SymmetricKey(data: tokenHash)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
        return bytesToHex(Data(mac))
    }

    /// `proof = hex(HMAC-SHA256(key = raw32(resumeAuthKey), data = UTF8(nonce)))`
    static func computeSignalingResumeProof(resumeTokenBytes: Data, nonce: String) throws -> String {
        var authKey = try deriveResumeAuthKey(resumeTokenBytes: resumeTokenBytes)
        defer { zeroize(&authKey) }
        return try computeSignalingReceiverProof(authKey: authKey, nonce: nonce)
    }

    static func computeSignalingInitialProof(secretBytes: Data, nonce: String) throws -> String {
        var authKey = try deriveInitialReceiverKey(secretBytes: secretBytes)
        defer { zeroize(&authKey) }
        return try computeSignalingReceiverProof(authKey: authKey, nonce: nonce)
    }

    private static func computeSignalingReceiverProof(authKey: Data, nonce: String) throws -> String {
        guard !nonce.isEmpty else {
            throw P2PShareError.protocolError(L10n.t("Empty nonce"))
        }
        let key = SymmetricKey(data: authKey)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: key)
        return bytesToHex(Data(mac))
    }

    // MARK: - Ephemeral ECDH & HELLO

    static func generateEphemeralKeyPair() -> (privateKey: P256.KeyAgreement.PrivateKey, publicKeyBytes: Data) {
        let priv = P256.KeyAgreement.PrivateKey()
        let pub = priv.publicKey.x963Representation
        precondition(pub.count == 65 && pub[0] == 0x04)
        return (priv, pub)
    }

    static func encodeHello(type: UInt8, mode: UInt8, publicKeyBytes: Data, nonce: Data) throws -> Data {
        guard type == P2PWire.msgHelloSender || type == P2PWire.msgHelloReceiver else {
            throw P2PShareError.protocolError(L10n.t("Invalid HELLO type"))
        }
        guard mode == P2PWire.modeInitial || mode == P2PWire.modeResume else {
            throw P2PShareError.protocolError(L10n.t("Invalid HELLO mode"))
        }
        guard publicKeyBytes.count == 65, publicKeyBytes[publicKeyBytes.startIndex] == 0x04 else {
            throw P2PShareError.protocolError(
                L10n.t("Invalid P-256 public key format (expected 65 bytes X9.63)")
            )
        }
        guard nonce.count == 32 else {
            throw P2PShareError.protocolError(L10n.t("Invalid nonce length (expected 32 bytes)"))
        }
        var out = Data(capacity: 100)
        out.append(type)
        out.append(P2PWire.protocolVersion)
        out.append(mode)
        out.append(publicKeyBytes)
        out.append(nonce)
        return out
    }

    static func decodeHello(_ bytes: Data, expectedType: UInt8? = nil) throws -> P2PHelloMessage {
        guard bytes.count == 100 else {
            throw P2PShareError.protocolError(L10n.f("Invalid HELLO length: %lld", bytes.count))
        }
        let type = bytes[bytes.startIndex]
        if let expectedType, type != expectedType {
            throw P2PShareError.protocolError(
                L10n.f("Unexpected HELLO type: 0x%@", String(type, radix: 16))
            )
        }
        guard type == P2PWire.msgHelloSender || type == P2PWire.msgHelloReceiver else {
            throw P2PShareError.protocolError(
                L10n.f("Unknown HELLO type: 0x%@", String(type, radix: 16))
            )
        }
        let version = bytes[bytes.startIndex + 1]
        guard version == P2PWire.protocolVersion else {
            throw P2PShareError.protocolError(
                L10n.f("Unsupported protocol version: %llu", UInt64(version))
            )
        }
        let mode = bytes[bytes.startIndex + 2]
        guard mode == P2PWire.modeInitial || mode == P2PWire.modeResume else {
            throw P2PShareError.protocolError(
                L10n.f("Unsupported handshake mode: %llu", UInt64(mode))
            )
        }
        let pubStart = bytes.index(bytes.startIndex, offsetBy: 3)
        let pubEnd = bytes.index(bytes.startIndex, offsetBy: 68)
        let pub = Data(bytes[pubStart..<pubEnd])
        guard pub.first == 0x04 else {
            throw P2PShareError.protocolError(
                L10n.t("Peer public key is not an uncompressed P-256 point")
            )
        }
        let nonce = Data(bytes[pubEnd..<bytes.endIndex])
        return P2PHelloMessage(
            type: type,
            version: version,
            mode: mode,
            publicKeyBytes: pub,
            nonce: nonce
        )
    }

    // MARK: - Transcript & Key Derivation

    static func computeTranscriptHash(
        version: UInt8 = P2PWire.protocolVersion,
        sessionIdBytes: Data,
        mode: UInt8,
        fpSender: String,
        fpReceiver: String,
        pubSender: Data,
        pubReceiver: Data,
        nonceSender: Data,
        nonceReceiver: Data
    ) throws -> Data {
        guard sessionIdBytes.count == 16 else {
            throw P2PShareError.protocolError(L10n.t("sessionIdBytes must be 16 bytes"))
        }
        guard mode == P2PWire.modeInitial || mode == P2PWire.modeResume else {
            throw P2PShareError.protocolError(L10n.t("Invalid handshake mode"))
        }
        guard pubSender.count == 65, pubReceiver.count == 65 else {
            throw P2PShareError.protocolError(L10n.t("Public keys must be 65 bytes each"))
        }
        guard nonceSender.count == 32, nonceReceiver.count == 32 else {
            throw P2PShareError.protocolError(L10n.t("Nonces must be 32 bytes each"))
        }

        let fpS = Data(fpSender.utf8)
        let fpR = Data(fpReceiver.utf8)
        guard fpS.count <= 0xffff, fpR.count <= 0xffff else {
            throw P2PShareError.protocolError(L10n.t("Fingerprint length exceeds UInt16"))
        }

        var preimage = Data()
        preimage.reserveCapacity(
            P2PWire.transcriptDomain.count + 1 + 16 + 1 + 2 + fpS.count + 2 + fpR.count + 65 + 65 + 32 + 32
        )
        preimage.append(P2PWire.transcriptDomain)
        preimage.append(version)
        preimage.append(sessionIdBytes)
        preimage.append(mode)
        appendUInt16BE(&preimage, UInt16(fpS.count))
        preimage.append(fpS)
        appendUInt16BE(&preimage, UInt16(fpR.count))
        preimage.append(fpR)
        preimage.append(pubSender)
        preimage.append(pubReceiver)
        preimage.append(nonceSender)
        preimage.append(nonceReceiver)

        return Data(SHA256.hash(data: preimage))
    }

    static func deriveHandshakeKeys(
        mode: UInt8,
        sessionIdBytes: Data,
        secretBytes: Data,
        resumeTokenBytes: Data? = nil,
        localPrivateKey: P256.KeyAgreement.PrivateKey,
        remotePublicKeyBytes: Data,
        transcriptHash: Data
    ) throws -> (authKey: SymmetricKey, sessionKey: SymmetricKey) {
        guard sessionIdBytes.count == 16 else {
            throw P2PShareError.protocolError(L10n.t("sessionIdBytes must be 16 bytes"))
        }
        guard secretBytes.count == 32 else {
            throw P2PShareError.protocolError(L10n.t("secretBytes must be 32 bytes"))
        }
        guard remotePublicKeyBytes.count == 65, remotePublicKeyBytes.first == 0x04 else {
            throw P2PShareError.protocolError(L10n.t("Invalid peer public key"))
        }
        guard transcriptHash.count == 32 else {
            throw P2PShareError.protocolError(L10n.t("transcriptHash must be 32 bytes"))
        }

        var ikmBase = Data()
        let authInfo: Data
        let pskInfo: Data

        if mode == P2PWire.modeInitial {
            ikmBase = secretBytes
            authInfo = P2PWire.infoInitialAuth
            pskInfo = P2PWire.infoInitialPSK
        } else if mode == P2PWire.modeResume {
            guard let resumeTokenBytes, resumeTokenBytes.count == 32 else {
                throw P2PShareError.protocolError(L10n.t("Resume mode requires a 32-byte resumeToken"))
            }
            ikmBase.reserveCapacity(64)
            ikmBase.append(secretBytes)
            ikmBase.append(resumeTokenBytes)
            authInfo = P2PWire.infoResumeAuth
            pskInfo = P2PWire.infoResumePSK
        } else {
            throw P2PShareError.protocolError(L10n.f("Unsupported mode: %llu", UInt64(mode)))
        }
        defer { zeroize(&ikmBase) }

        let baseKey = SymmetricKey(data: ikmBase)
        let authKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: baseKey,
            salt: sessionIdBytes,
            info: authInfo,
            outputByteCount: 32
        )
        let pskSym = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: baseKey,
            salt: sessionIdBytes,
            info: pskInfo,
            outputByteCount: 32
        )

        let remotePub: P256.KeyAgreement.PublicKey
        do {
            remotePub = try P256.KeyAgreement.PublicKey(x963Representation: remotePublicKeyBytes)
        } catch {
            throw P2PShareError.protocolError(L10n.t("Invalid P-256 point from peer"))
        }

        let sharedSecret: SharedSecret
        do {
            sharedSecret = try localPrivateKey.sharedSecretFromKeyAgreement(with: remotePub)
        } catch {
            throw P2PShareError.protocolError(L10n.t("ECDH computation failed"))
        }

        var ecdhRaw = sharedSecret.withUnsafeBytes { Data($0) }
        var pskRaw = pskSym.withUnsafeBytes { Data($0) }
        var sessionIkm = Data()
        sessionIkm.reserveCapacity(64)
        sessionIkm.append(ecdhRaw)
        sessionIkm.append(pskRaw)
        defer {
            zeroize(&ecdhRaw)
            zeroize(&pskRaw)
            zeroize(&sessionIkm)
        }

        let sessionKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sessionIkm),
            salt: transcriptHash,
            info: P2PWire.infoAEAD,
            outputByteCount: 32
        )

        return (authKey: authKey, sessionKey: sessionKey)
    }

    // MARK: - Mutual HMAC Confirmation

    static func computeAuthMessage(
        authKey: SymmetricKey,
        transcriptHash: Data,
        role: P2PRole
    ) -> Data {
        var data = Data()
        data.reserveCapacity(transcriptHash.count + 8)
        data.append(transcriptHash)
        data.append(role == .sender ? P2PWire.labelSender : P2PWire.labelReceiver)

        let mac = HMAC<SHA256>.authenticationCode(for: data, using: authKey)
        var out = Data(capacity: 33)
        out.append(role == .sender ? P2PWire.msgAuthSender : P2PWire.msgAuthReceiver)
        out.append(contentsOf: mac)
        return out
    }

    static func verifyAuthMessage(
        authKey: SymmetricKey,
        transcriptHash: Data,
        expectedRole: P2PRole,
        message: Data
    ) -> Bool {
        let expectedType: UInt8 = expectedRole == .sender ? P2PWire.msgAuthSender : P2PWire.msgAuthReceiver
        guard message.count == 33, message[message.startIndex] == expectedType else {
            return false
        }
        var data = Data()
        data.reserveCapacity(transcriptHash.count + 8)
        data.append(transcriptHash)
        data.append(expectedRole == .sender ? P2PWire.labelSender : P2PWire.labelReceiver)

        let base = message.startIndex
        let providedMac = message.subdata(in: (base + 1)..<(base + 33))
        return HMAC<SHA256>.isValidAuthenticationCode(providedMac, authenticating: data, using: authKey)
    }

    // MARK: - Inner Message Codecs

    static func encodeJsonInner<T: Encodable>(_ typeByte: UInt8, payload: T) throws -> Data {
        let encoder = JSONEncoder()
        let body = try encoder.encode(payload)
        var out = Data(capacity: 1 + body.count)
        out.append(typeByte)
        out.append(body)
        return out
    }

    static func decodeJsonInner<T: Decodable>(_ plaintext: Data, expectedType: UInt8, as type: T.Type) throws -> T {
        guard plaintext.count >= 2 else {
            throw P2PShareError.protocolError(L10n.t("Inner JSON message is too short"))
        }
        let actualType = plaintext[plaintext.startIndex]
        guard actualType == expectedType else {
            throw P2PShareError.protocolError(
                L10n.f(
                    "Unexpected message type: 0x%@ (expected 0x%@)",
                    String(actualType, radix: 16),
                    String(expectedType, radix: 16)
                )
            )
        }
        let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)
        do {
            return try JSONDecoder().decode(T.self, from: body)
        } catch {
            throw P2PShareError.protocolError(
                L10n.f("Invalid JSON format for message 0x%@", String(expectedType, radix: 16))
            )
        }
    }

    static func encodeChunkInner(fileId: UInt32, offset: UInt64, payload: Data) -> Data {
        var out = Data(capacity: 17 + payload.count)
        out.append(P2PWire.innerChunk)
        appendUInt32BE(&out, fileId)
        appendUInt64BE(&out, offset)
        appendUInt32BE(&out, UInt32(payload.count))
        out.append(payload)
        return out
    }

    static func decodeChunkInner(_ plaintext: Data) throws -> P2PChunkMessage {
        guard plaintext.count >= 17, plaintext[plaintext.startIndex] == P2PWire.innerChunk else {
            throw P2PShareError.protocolError(L10n.t("Invalid CHUNK header"))
        }
        let base = plaintext.startIndex
        let fileId = readUInt32BE(plaintext, offset: base + 1)
        let offset = readUInt64BE(plaintext, offset: base + 5)
        let length = readUInt32BE(plaintext, offset: base + 13)
        guard length > 0 else {
            throw P2PShareError.protocolError(L10n.t("Empty CHUNK (0 bytes) is not allowed"))
        }
        guard plaintext.count == 17 + Int(length) else {
            throw P2PShareError.protocolError(
                L10n.f(
                    "CHUNK length mismatch: header=%llu, actual=%lld",
                    UInt64(length),
                    plaintext.count - 17
                )
            )
        }
        let payloadStart = plaintext.index(base, offsetBy: 17)
        let payload = Data(plaintext[payloadStart..<plaintext.endIndex])
        return P2PChunkMessage(fileId: fileId, offset: offset, length: length, payload: payload)
    }

    private static let allowedThumbnailMimes: Set<String> = ["image/jpeg", "image/png", "image/webp"]

    static func encodeThumbnailDataInner(
        fileId: UInt32,
        ok: Bool,
        mimeType: String = "image/jpeg",
        data: Data = Data()
    ) throws -> Data {
        let mimeBytes: Data
        let payload: Data
        if ok {
            guard allowedThumbnailMimes.contains(mimeType) else {
                throw P2PShareError.protocolError("Unsupported thumbnail MIME type: \(mimeType)")
            }
            mimeBytes = Data(mimeType.utf8)
            guard !mimeBytes.isEmpty, mimeBytes.count <= 255 else {
                throw P2PShareError.protocolError("Invalid thumbnail MIME length")
            }
            guard !data.isEmpty, data.count <= P2PShareConstants.maxThumbnailBytes else {
                throw P2PShareError.protocolError("Thumbnail payload size out of bounds")
            }
            payload = data
        } else {
            mimeBytes = Data()
            payload = Data()
        }

        var out = Data(capacity: 11 + mimeBytes.count + payload.count)
        out.append(P2PWire.innerThumbnailData)
        appendUInt32BE(&out, fileId)
        out.append(ok ? 1 : 0)
        out.append(UInt8(mimeBytes.count))
        out.append(mimeBytes)
        appendUInt32BE(&out, UInt32(payload.count))
        out.append(payload)
        return out
    }

    static func decodeThumbnailDataInner(_ plaintext: Data) throws -> P2PThumbnailDataMessage {
        guard plaintext.count >= 11, plaintext[plaintext.startIndex] == P2PWire.innerThumbnailData else {
            throw P2PShareError.protocolError("Malformed THUMBNAIL_DATA header")
        }
        let base = plaintext.startIndex
        let fileId = readUInt32BE(plaintext, offset: base + 1)
        let status = plaintext[base + 5]
        guard status == 0 || status == 1 else {
            throw P2PShareError.protocolError("Invalid THUMBNAIL_DATA status")
        }
        let mimeLen = Int(plaintext[base + 6])
        guard plaintext.count >= 11 + mimeLen else {
            throw P2PShareError.protocolError("Malformed THUMBNAIL_DATA mime length")
        }
        let mimeStart = plaintext.index(base, offsetBy: 7)
        let mimeEnd = plaintext.index(mimeStart, offsetBy: mimeLen)
        let mimeType = mimeLen > 0 ? (String(data: plaintext[mimeStart..<mimeEnd], encoding: .utf8) ?? "") : ""
        if mimeLen > 0 && mimeType.isEmpty {
            throw P2PShareError.protocolError("Invalid UTF-8 in THUMBNAIL_DATA mimeType")
        }
        let dataLen = Int(readUInt32BE(plaintext, offset: base + 7 + mimeLen))
        guard plaintext.count == 11 + mimeLen + dataLen else {
            throw P2PShareError.protocolError("THUMBNAIL_DATA length mismatch")
        }
        if status == 0 {
            guard mimeLen == 0, dataLen == 0 else {
                throw P2PShareError.protocolError("Unavailable THUMBNAIL_DATA must have empty payload")
            }
            return P2PThumbnailDataMessage(fileId: fileId, ok: false, mimeType: "", data: Data())
        }
        guard allowedThumbnailMimes.contains(mimeType),
              dataLen > 0,
              dataLen <= P2PShareConstants.maxThumbnailBytes else {
            throw P2PShareError.protocolError("Invalid thumbnail MIME or size")
        }
        let payloadStart = plaintext.index(base, offsetBy: 11 + mimeLen)
        return P2PThumbnailDataMessage(
            fileId: fileId,
            ok: true,
            mimeType: mimeType,
            data: Data(plaintext[payloadStart..<plaintext.endIndex])
        )
    }

    static func validateManifest(_ manifest: P2PManifest, mode: UInt8) throws -> (manifest: P2PManifest, resumeTokenBytes: Data?) {
        guard manifest.version == 1 else {
            throw P2PShareError.protocolError(
                L10n.f("Unsupported manifest version: %lld", manifest.version)
            )
        }
        _ = try P2PPathPolicy.validateShareName(manifest.shareName)
        guard !manifest.files.isEmpty, manifest.files.count <= 50_000 else {
            throw P2PShareError.protocolError(
                L10n.t("Manifest must contain between 1 and 50,000 files")
            )
        }
        if !manifest.isMultiFile {
            guard manifest.files.count == 1 else {
                throw P2PShareError.protocolError(
                    L10n.t("Single-file manifest must contain exactly 1 file")
                )
            }
        }

        var seenIds: Set<UInt32> = []
        var seenNormPaths: Set<String> = []
        var sumSize: UInt64 = 0

        for file in manifest.files {
            guard seenIds.insert(file.id).inserted else {
                throw P2PShareError.protocolError(
                    L10n.f("Duplicate fileId in manifest: %llu", UInt64(file.id))
                )
            }
            _ = try P2PPathPolicy.validateRelPath(file.relPath)
            let norm = P2PPathPolicy.normalizedCollisionKey(file.relPath)
            guard seenNormPaths.insert(norm).inserted else {
                throw P2PShareError.pathRejected(
                    L10n.f("Filename collision in manifest: %@", file.relPath)
                )
            }
            let (nextSum, overflow) = sumSize.addingReportingOverflow(file.size)
            guard !overflow else {
                throw P2PShareError.protocolError(L10n.t("Manifest total size overflow"))
            }
            sumSize = nextSum
        }

        guard sumSize == manifest.totalSize else {
            throw P2PShareError.protocolError(L10n.t("Manifest totalSize mismatch"))
        }

        var resumeBytes: Data?
        if let tokenHex = manifest.resumeToken {
            guard mode == P2PWire.modeInitial else {
                throw P2PShareError.protocolError(L10n.t("resumeToken is only allowed in initial mode"))
            }
            guard isValidHex64(tokenHex) else {
                throw P2PShareError.protocolError(L10n.t("Invalid resumeToken format in manifest"))
            }
            resumeBytes = try hexToBytes(tokenHex)
        }

        return (manifest, resumeBytes)
    }

    // MARK: - Big-Endian Integer Helpers

    static func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    static func appendUInt64BE(_ data: inout Data, _ value: UInt64) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    static func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        (UInt64(data[offset]) << 56)
            | (UInt64(data[offset + 1]) << 48)
            | (UInt64(data[offset + 2]) << 40)
            | (UInt64(data[offset + 3]) << 32)
            | (UInt64(data[offset + 4]) << 24)
            | (UInt64(data[offset + 5]) << 16)
            | (UInt64(data[offset + 6]) << 8)
            | UInt64(data[offset + 7])
    }
}

/// Строгий потокобезопасный AEAD-шифратор сессии с монотонным 64-битным seq и привязкой epoch/sessionId.
/// Header (13B): [0x10][dir(1B)][epoch(3B BE)][seq(8B BE)]
/// Nonce  (12B): header[1..13]
/// AAD    (29B): header[0..13] || sessionIdBytes(16B)
final class P2PSessionCipher: @unchecked Sendable {
    private let lock = NSLock()
    private let sessionKey: SymmetricKey
    private let sessionIdBytes: Data
    private let sendDir: UInt8
    private let recvDir: UInt8
    let epoch: UInt32

    private var _sendSeq: UInt64 = 0
    private var _recvSeq: UInt64 = 0

    var sendSeq: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _sendSeq
    }

    var recvSeq: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _recvSeq
    }

    init(sessionKey: SymmetricKey, sessionIdBytes: Data, localRole: P2PRole, epoch: UInt32 = 0) throws {
        guard sessionIdBytes.count == 16 else {
            throw P2PShareError.protocolError(L10n.t("sessionIdBytes must be 16 bytes"))
        }
        guard epoch <= 0x00ff_ffff else {
            throw P2PShareError.protocolError(L10n.t("epoch exceeds 24-bit maximum"))
        }
        self.sessionKey = sessionKey
        self.sessionIdBytes = sessionIdBytes
        self.epoch = epoch
        self.sendDir = localRole == .sender ? P2PWire.dirSenderToReceiver : P2PWire.dirReceiverToSender
        self.recvDir = localRole == .sender ? P2PWire.dirReceiverToSender : P2PWire.dirSenderToReceiver
    }

    func encrypt(_ plaintext: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        guard _sendSeq < UInt64.max else {
            throw P2PShareError.protocolError(L10n.t("AEAD sequence counter exhausted"))
        }

        var header = Data(capacity: 13)
        header.append(P2PWire.msgEncryptedFrame)
        header.append(sendDir)
        header.append(UInt8((epoch >> 16) & 0xff))
        header.append(UInt8((epoch >> 8) & 0xff))
        header.append(UInt8(epoch & 0xff))
        P2PCrypto.appendUInt64BE(&header, _sendSeq)

        let headerBase = header.startIndex
        let nonceData = header.subdata(in: (headerBase + 1)..<(headerBase + 13))
        var aad = Data(capacity: 29)
        aad.append(header)
        aad.append(sessionIdBytes)

        let nonce = try AES.GCM.Nonce(data: nonceData)
        let sealed = try AES.GCM.seal(plaintext, using: sessionKey, nonce: nonce, authenticating: aad)

        _sendSeq += 1

        var frame = Data(capacity: 13 + sealed.ciphertext.count + sealed.tag.count)
        frame.append(header)
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)
        return frame
    }

    func decrypt(_ frame: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        guard frame.count >= 30 else {
            throw P2PShareError.protocolError(L10n.t("Encrypted frame is too short"))
        }
        let base = frame.startIndex
        guard frame[base] == P2PWire.msgEncryptedFrame else {
            throw P2PShareError.protocolError(
                L10n.f("Unexpected frame type: 0x%@", String(frame[base], radix: 16))
            )
        }
        guard frame[base + 1] == recvDir else {
            throw P2PShareError.protocolError(
                L10n.f("Unexpected frame direction: 0x%@", String(frame[base + 1], radix: 16))
            )
        }
        let frameEpoch = (UInt32(frame[base + 2]) << 16)
            | (UInt32(frame[base + 3]) << 8)
            | UInt32(frame[base + 4])
        guard frameEpoch == epoch else {
            throw P2PShareError.protocolError(
                L10n.f("Unexpected frame epoch: %llu (expected %llu)", UInt64(frameEpoch), UInt64(epoch))
            )
        }
        let seq = P2PCrypto.readUInt64BE(frame, offset: base + 5)
        guard seq == _recvSeq else {
            throw P2PShareError.protocolError(
                L10n.f("Out-of-order or replayed seq: %llu (expected %llu)", seq, _recvSeq)
            )
        }

        let header = frame.subdata(in: base..<(base + 13))
        let nonceData = frame.subdata(in: (base + 1)..<(base + 13))
        var aad = Data(capacity: 29)
        aad.append(header)
        aad.append(sessionIdBytes)

        let ctEnd = frame.endIndex - 16
        let ciphertext = frame.subdata(in: (base + 13)..<ctEnd)
        let tag = frame.subdata(in: ctEnd..<frame.endIndex)

        let nonce = try AES.GCM.Nonce(data: nonceData)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(box, using: sessionKey, authenticating: aad)
        } catch {
            throw P2PShareError.protocolError(
                L10n.t("AES-256-GCM decryption or tag verification failed")
            )
        }

        // Увеличиваем recvSeq СТРОГО ПОСЛЕ успешной аутентифицированной расшифровки
        _recvSeq += 1
        return plaintext
    }
}
