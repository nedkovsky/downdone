import CryptoKit
import Foundation
import Network

enum LANError: LocalizedError, Equatable {
    case invalidFrame
    case protocolViolation
    case codeMismatch
    case declined
    case disconnected
    case timedOut

    var errorDescription: String? {
        switch self {
        case .invalidFrame, .protocolViolation: L10n.t("Invalid local transfer data.")
        case .codeMismatch: L10n.t("The verification codes do not match.")
        case .declined: L10n.t("The receiver declined the transfer.")
        case .disconnected: L10n.t("The local connection was closed.")
        case .timedOut: L10n.t("The local transfer timed out.")
        }
    }
}

enum LANFrame {
    static let maximumPayload = 1 << 20

    static func encode(_ payload: Data) throws -> Data {
        guard (1...maximumPayload).contains(payload.count) else { throw LANError.invalidFrame }
        var bytes = Data(capacity: 4 + payload.count)
        P2PCrypto.appendUInt32BE(&bytes, UInt32(payload.count))
        bytes.append(payload)
        return bytes
    }

    static func payloadLength(_ header: Data) throws -> Int {
        guard header.count == 4 else { throw LANError.invalidFrame }
        let count = Int(P2PCrypto.readUInt32BE(header, offset: header.startIndex))
        guard (1...maximumPayload).contains(count) else { throw LANError.invalidFrame }
        return count
    }

    static func decode(_ bytes: Data) throws -> Data {
        let length = try payloadLength(Data(bytes.prefix(4)))
        guard bytes.count == 4 + length else { throw LANError.invalidFrame }
        return Data(bytes.dropFirst(4))
    }
}

struct LANHandshake: Sendable {
    private static let domain = Data("DownDone-LAN-v1".utf8)
    private let role: P2PRole
    private let privateKey: P256.KeyAgreement.PrivateKey
    let reveal: Data

    init(role: P2PRole) {
        self.init(role: role, privateKey: P2PCrypto.generateEphemeralKeyPair().privateKey,
                  secureNonce: P2PCrypto.randomBytes(count: 32))
    }

    init(role: P2PRole, privateKey: P256.KeyAgreement.PrivateKey, nonce: Data) throws {
        guard nonce.count == 32 else { throw LANError.protocolViolation }
        self.init(role: role, privateKey: privateKey, secureNonce: nonce)
    }

    private init(role: P2PRole, privateKey: P256.KeyAgreement.PrivateKey, secureNonce: Data) {
        self.role = role
        self.privateKey = privateKey
        self.reveal = privateKey.publicKey.x963Representation + secureNonce
    }

    var commitment: Data { Self.commit(reveal, role: role) }

    private static func commit(_ reveal: Data, role: P2PRole) -> Data {
        Data(SHA256.hash(data: domain + Data("/commit/\(role.rawValue)".utf8) + reveal))
    }

    func establish(peerCommitment: Data, peerReveal: Data) throws -> LANKeys {
        let peerRole: P2PRole = role == .sender ? .receiver : .sender
        guard peerReveal.count == 97, peerReveal.first == 4,
              peerCommitment == Self.commit(peerReveal, role: peerRole) else {
            throw LANError.protocolViolation
        }

        let peer = try P256.KeyAgreement.PublicKey(x963Representation: peerReveal.prefix(65))
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        let reveals = role == .sender ? reveal + peerReveal : peerReveal + reveal
        let hash = Data(SHA256.hash(data: Self.domain + Data("/transcript".utf8) + reveals))
        func derive(_ label: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: hash, sharedInfo: Self.domain + Data("/\(label)".utf8),
                outputByteCount: 32
            )
        }
        let senderKey = derive("sender-to-receiver")
        let receiverKey = derive("receiver-to-sender")
        let sasBytes = derive("sas").withUnsafeBytes { Data($0.prefix(4)) }
        let digits = String(P2PCrypto.readUInt32BE(sasBytes, offset: 0) % 1_000_000)
        return try LANKeys(
            code: String(repeating: "0", count: 6 - digits.count) + digits,
            sendKey: role == .sender ? senderKey : receiverKey,
            receiveKey: role == .sender ? receiverKey : senderKey,
            transcript: hash, role: role
        )
    }
}

struct LANKeys: Sendable {
    let code: String
    let transcript: Data
    private let sendCipher: P2PSessionCipher
    private let receiveCipher: P2PSessionCipher

    init(code: String, sendKey: SymmetricKey, receiveKey: SymmetricKey, transcript: Data, role: P2PRole) throws {
        self.code = code
        self.transcript = transcript
        let sessionID = Data(transcript.prefix(16))
        sendCipher = try P2PSessionCipher(sessionKey: sendKey, sessionIdBytes: sessionID, localRole: role)
        receiveCipher = try P2PSessionCipher(sessionKey: receiveKey, sessionIdBytes: sessionID, localRole: role)
    }

    func encrypt(_ data: Data) throws -> Data { try sendCipher.encrypt(data) }
    func decrypt(_ data: Data) throws -> Data { try receiveCipher.decrypt(data) }
}

/// A connection has one reader and one writer. It bounds each receive before Network allocates its buffer.
final class LANConnection: Sendable {
    private let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
        connection.start(queue: DispatchQueue(label: "DownDone.LAN.TCP", qos: .userInitiated))
    }

    func close() { connection.forceCancel() }

    func send(_ frame: Data) async throws {
        try await sendEncoded(LANFrame.encode(frame))
    }

    // The caller concatenates complete, individually bounded frames. TCP preserves their order.
    func sendEncoded(_ bytes: Data) async throws {
        try await perform(timeout: .seconds(30)) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.connection.send(content: bytes, completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                })
            }
        }
    }

    func receive(timeout: Duration = .seconds(30)) async throws -> Data {
        try await perform(timeout: timeout) {
            let header = try await self.read(count: 4)
            return try await self.read(count: LANFrame.payloadLength(header))
        }
    }

    private func read(count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error.map { $0 as Error } ?? LANError.disconnected)
                }
            }
        }
    }

    private func perform<T: Sendable>(
        timeout: Duration, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask(operation: operation)
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw LANError.timedOut
                }
                defer { group.cancelAll() }
                do {
                    guard let result = try await group.next() else { throw LANError.disconnected }
                    return result
                } catch {
                    close()
                    throw error
                }
            }
        } onCancel: {
            close()
        }
    }
}
