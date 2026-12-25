import CryptoKit
import Foundation

/// One authenticated signaling connection. No board or file data travels on this socket.
actor SharedSpaceHostSession {
    enum Failure: Error { case registration, handshake, invalidMessage }
    private let socket: URLSessionWebSocketTask
    private let access: SharedSpaceAccessController
    private let organizer: String
    private var invite: SharedSpaceInviteLink
    private var pin: String
    private var failures: [Date] = []

    private init(socket: URLSessionWebSocketTask, access: SharedSpaceAccessController,
                 organizer: String, invite: SharedSpaceInviteLink) {
        self.socket = socket
        self.access = access
        self.organizer = organizer
        self.invite = invite
        self.pin = Self.newPIN()
    }

    private static func newPIN() -> String {
        String(format: "%04d", Int.random(in: 0...9999))
    }

    static func start(created: CreatedSharedSpaceResult, identity: SharedSpaceDeviceIdentity,
                      access: SharedSpaceAccessController) async throws -> SharedSpaceHostSession {
        let invite = created.inviteLink
        let space = created.document.space
        guard space.organizerDeviceId == identity.deviceId, invite.spaceId == space.spaceId else {
            throw Failure.registration
        }
        var request = URLRequest(url: invite.originURL.appendingPathComponent("api/v1/spaces"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = ["spaceId": space.spaceId, "organizerDeviceId": identity.deviceId,
                                     "organizerPublicKeyB64": identity.publicKeyB64]
        payload["expiresAtMs"] = space.expiresAtMs
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let session = URLSession(configuration: .ephemeral)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 201, response.url == request.url,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              body["spaceId"] as? String == space.spaceId,
              let token = body["hostToken"] as? String, token.utf8.count == 43,
              var endpoint = URLComponents(url: invite.originURL, resolvingAgainstBaseURL: false)
        else { throw Failure.registration }
        endpoint.scheme = endpoint.scheme == "https" ? "wss" : "ws"
        endpoint.path = "/ws/v1/spaces"
        guard let url = endpoint.url else { throw Failure.registration }
        let socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 128 * 1024
        let host = SharedSpaceHostSession(socket: socket, access: access,
                                          organizer: identity.deviceId, invite: invite)
        socket.resume()
        do {
            try await host.authenticate(token)
            return host
        } catch {
            socket.cancel(with: .goingAway, reason: nil)
            throw error
        }
    }

    private func receive() async throws -> [String: Any] {
        guard case .string(let text) = try await socket.receive(),
              let message = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { throw Failure.invalidMessage }
        return message
    }

    private func send(_ fields: [String: String]) async throws {
        try await socket.send(.string(String(decoding: JSONEncoder().encode(fields), as: UTF8.self)))
    }

    private func authenticate(_ token: String) async throws {
        let challenge = try await receive()
        guard challenge["type"] as? String == "CHALLENGE", let nonce = challenge["nonce"] as? String
        else { throw Failure.handshake }
        let key = SymmetricKey(data: SHA256.hash(data: Data(token.utf8)))
        let bytes = Data("dd-space-host-v1:\(invite.spaceId):\(nonce)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: bytes, using: key)
        try await send(["type": "SPACE_AUTH_HOST", "spaceId": invite.spaceId,
                        "proof": P2PCrypto.bytesToHex(Data(mac))])
        let ready = try await receive()
        guard ready["type"] as? String == "SPACE_HOST_OK",
              ready["spaceId"] as? String == invite.spaceId,
              ready["organizerDeviceId"] as? String == organizer else { throw Failure.handshake }
    }

    func invitation() -> (SharedSpaceInviteLink, String) { (invite, pin) }

    func rotate() throws {
        invite = try access.rotateInvite(spaceId: invite.spaceId, actorDeviceId: organizer,
                                         originURL: invite.originURL, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
        let old = pin
        repeat { pin = Self.newPIN() } while pin == old
        failures.removeAll()
    }

    private func approve(_ msg: [String: Any], id: String, nonce: String) -> Bool {
        let now = Date()
        let limits = SharedSpaceLimits.current
        failures.removeAll { now.timeIntervalSince($0) >= Double(limits.inviteRateLimitWindowSeconds) }
        guard failures.count < limits.inviteRateLimitMaxAttempts,
              msg["spaceId"] as? String == invite.spaceId,
              msg["inviteId"] as? String == invite.inviteId,
              let key = msg["publicKeyB64"] as? String,
              let name = msg["displayName"] as? String,
              let proof = msg["proof"] as? String, proof.utf8.count == 43 else { return false }
        do {
            let box = try AES.GCM.SealedBox(combined: P2PCrypto.base64UrlDecode(proof))
            let aad = "dd-space-pin-v1:\(invite.spaceId):\(invite.inviteId):\(nonce):\(id):\(key)"
            let clear = try AES.GCM.open(box, using: SymmetricKey(data: invite.secretBytes),
                                         authenticating: Data(aad.utf8))
            guard clear == Data(pin.utf8) else {
                failures.append(now)
                return false
            }
            let ms = Int64(now.timeIntervalSince1970 * 1000)
            _ = try access.submitJoinRequest(spaceId: invite.spaceId, inviteId: invite.inviteId,
                providedSecretHashHex: invite.inviteSecretHashHex, deviceId: id,
                publicKeyB64: key, displayName: name, isTemporaryGuest: true, nowMs: ms)
            try access.admitPendingMember(spaceId: invite.spaceId, actorDeviceId: organizer,
                                          targetDeviceId: id, assignedRole: .member, nowMs: ms)
            return true
        } catch { return false }
    }

    private var guests = Set<String>()

    private func disconnect(_ id: String) {
        guard guests.remove(id) != nil else { return }
        try? access.leaveSpace(spaceId: invite.spaceId, actorDeviceId: id,
                               nowMs: Int64(Date().timeIntervalSince1970 * 1000))
    }

    func run(onChange: @MainActor @Sendable () -> Void) async throws {
        defer { for id in guests { disconnect(id) } }
        defer { socket.cancel(with: .goingAway, reason: nil) }
        while !Task.isCancelled {
            let msg = try await receive()
            if msg["type"] as? String == "SPACE_CLOSED" { return }
            if msg["type"] as? String == "SPACE_PEER_LEFT", let id = msg["peerId"] as? String {
                disconnect(id)
                await onChange()
                continue
            }
            guard msg["type"] as? String == "SPACE_JOIN_REQUEST",
                  let id = msg["peerId"] as? String, let nonce = msg["requestId"] as? String else { continue }
            let allowed = approve(msg, id: id, nonce: nonce)
            if allowed { guests.insert(id) }
            try await send(["type": allowed ? "SPACE_ADMIT_PEER" : "SPACE_DENY_PEER",
                            "peerId": id, "requestId": nonce, "role": "member"])
            if allowed { await onChange() }
        }
    }

    func stop() { socket.cancel(with: .goingAway, reason: nil) }
}
