import CryptoKit
import Foundation

private final class GuestSocketPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// A single temporary guest connection. This socket carries signaling only.
actor SharedSpaceGuestSession {
    enum Failure: Error { case invalidLink, invalidPIN, invalidMessage, notAdmitted, alreadyStarted }
    struct Admission: Sendable {
        let role: SpaceRole
        let identity: SharedSpaceDeviceIdentity
        let organizerId: String
        let organizerPublicKey: String
        let iceServers: [String]
    }
    enum Event: Sendable {
        case checking, waitingForApproval
        case admitted(Admission)
        case offer(String)
        case ice(candidate: String, sdpMid: String?, sdpMLineIndex: Int?)
        case ended(String)
    }

    private let spaceId: String
    private let inviteId: String
    private let name: String
    private var credentials: (secret: SymmetricKey, pin: Data)?
    private let identity = SharedSpaceDeviceIdentity()
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private var started = false
    private var stopped: String?
    private var timeout: Task<Void, Never>?
    private var organizer: String?
    private var challenge: String?

    init(link: SharedSpaceInviteLink, name: String, pin: String) throws {
        guard pin.utf8.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw Failure.invalidPIN
        }
        let origin = link.originURL
        let allowed = origin.scheme == "https" && (origin.port == nil || origin.port == 443) &&
            [P2PShareConstants.productionHost, P2PShareConstants.legacyHost].contains(origin.host ?? "")
        let loopback = SharedSpaceInviteLink.defaultAllowLoopback && origin.scheme == "http" &&
            ["127.0.0.1", "localhost", "[::1]"].contains(origin.host ?? "")
        guard allowed || loopback, origin.user == nil, origin.password == nil,
              link.secretBytes.count == 32, P2PCrypto.base64UrlEncode(link.secretBytes) == link.secretString,
              var endpoint = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              endpoint.query == nil, endpoint.fragment == nil else { throw Failure.invalidLink }
        endpoint.scheme = loopback ? "ws" : "wss"
        endpoint.path = "/ws/v1/spaces"
        guard let url = endpoint.url else { throw Failure.invalidLink }
        self.name = try SharedSpaceValidator.validateDeviceName(name)
        spaceId = link.spaceId
        inviteId = link.inviteId
        credentials = (SymmetricKey(data: link.secretBytes), Data(pin.utf8))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration, delegate: GuestSocketPolicy(), delegateQueue: nil)
        socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 128 * 1024
    }

    private func end(_ reason: String) {
        guard stopped == nil else { return }
        stopped = reason
        timeout?.cancel()
        credentials = nil
        organizer = nil
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func stop() { end("CANCELLED") }

    private func armTimeout(seconds: Int) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            await self?.end("TIMEOUT")
        }
    }

    private func send(_ message: [String: Any]) async throws {
        let bytes = try JSONSerialization.data(withJSONObject: message)
        try await socket.send(.string(String(decoding: bytes, as: UTF8.self)))
    }

    private func join(nonce: String) async throws {
        guard let credentials, nonce.utf8.count == 64,
              nonce.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure.invalidMessage
        }
        self.credentials = nil
        let aad = "dd-space-pin-v1:\(spaceId):\(inviteId):\(nonce):\(identity.deviceId):\(identity.publicKeyB64)"
        let box = try AES.GCM.seal(credentials.pin, using: credentials.secret, authenticating: Data(aad.utf8))
        guard let proof = box.combined else { throw Failure.invalidMessage }
        try await send(["type": "SPACE_JOIN", "spaceId": spaceId, "inviteId": inviteId,
                        "deviceId": identity.deviceId, "publicKeyB64": identity.publicKeyB64,
                        "displayName": name, "isGuest": true, "proof": P2PCrypto.base64UrlEncode(proof)])
    }

    static func stunServers(_ input: Any?) throws -> [String] {
        guard let entries = input as? [[String: Any]] else { throw Failure.invalidMessage }
        var result = [String]()
        for entry in entries {
            let urls = (entry["urls"] as? String).map { [$0] } ?? (entry["urls"] as? [String] ?? [])
            guard entry.count == 1, !urls.isEmpty, urls.allSatisfy(P2PIceServerPolicy.isValidStunURL)
            else { throw Failure.invalidMessage }
            result.append(contentsOf: urls)
        }
        return P2PIceServerPolicy.filterStunOnly(result)
    }

    func run(onEvent: @Sendable (Event) async -> Void) async throws {
        guard !started, stopped == nil else { throw Failure.alreadyStarted }
        started = true
        armTimeout(seconds: 30)
        socket.resume()
        var iceServers: [String]?
        var waiting = false
        do {
            while stopped == nil {
                guard case .string(let text) = try await socket.receive(),
                      let msg = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      let type = msg["type"] as? String else {
                    throw Failure.invalidMessage
                }
                if let rawID = msg["spaceId"], rawID as? String != spaceId { throw Failure.invalidMessage }
                let own = msg["peerId"] as? String == identity.deviceId
                switch type {
                case "CHALLENGE":
                    guard let nonce = msg["nonce"] as? String else { throw Failure.invalidMessage }
                    try await join(nonce: nonce)
                    challenge = nonce
                case "SPACE_JOIN_PENDING":
                    guard own, challenge != nil, iceServers == nil else { throw Failure.invalidMessage }
                    iceServers = try Self.stunServers(msg["iceServers"])
                    await onEvent(.checking)
                case "SPACE_APPROVAL_PENDING":
                    guard own, !waiting, iceServers != nil, organizer == nil,
                          msg["requestId"] as? String == challenge else { throw Failure.invalidMessage }
                    waiting = true
                    armTimeout(seconds: 300)
                    await onEvent(.waitingForApproval)
                case "SPACE_ADMITTED":
                    guard own, organizer == nil, let iceServers,
                          let id = msg["organizerDeviceId"] as? String, !id.isEmpty, id != identity.deviceId,
                          let key = msg["organizerPublicKeyB64"] as? String,
                          let bytes = try? P2PCrypto.base64UrlDecode(key), P2PCrypto.base64UrlEncode(bytes) == key,
                          (try? P256.Signing.PublicKey(x963Representation: bytes)) != nil,
                          let role = SpaceRole(rawValue: msg["role"] as? String ?? ""), role != .organizer
                    else { throw Failure.invalidMessage }
                    organizer = id
                    timeout?.cancel()
                    await onEvent(.admitted(Admission(role: role, identity: identity, organizerId: id,
                                                      organizerPublicKey: key, iceServers: iceServers)))
                case "SPACE_OFFER", "SPACE_ICE_CANDIDATE":
                    guard let organizer, msg["fromPeerId"] as? String == organizer,
                          msg["toPeerId"] as? String == identity.deviceId else { continue }
                    if type == "SPACE_OFFER" {
                        guard let sdp = msg["sdp"] as? String, !sdp.isEmpty else { throw Failure.invalidMessage }
                        await onEvent(.offer(sdp))
                    } else {
                        guard let candidate = msg["candidate"] as? String else { throw Failure.invalidMessage }
                        await onEvent(.ice(candidate: candidate, sdpMid: msg["sdpMid"] as? String,
                                           sdpMLineIndex: msg["sdpMLineIndex"] as? Int))
                    }
                case "SPACE_ACCESS_DENIED", "SPACE_PAUSED", "SPACE_SAVED", "SPACE_EXPIRED", "SPACE_CLOSED":
                    end(type)
                case "SPACE_ORGANIZER_STATUS" where msg["online"] as? Bool == false: end("ORGANIZER_OFFLINE")
                case "SPACE_PEER_REVOKED" where own: end("SPACE_ACCESS_DENIED")
                case "ERROR":
                    let code = msg["code"] as? String ?? ""
                    end(code.range(of: "^[A-Z_]{1,64}$", options: .regularExpression) != nil ? code : "ERROR")
                default: continue
                }
            }
        } catch {
            if stopped == nil {
                end(error is Failure ? "INVALID_MESSAGE" : "DISCONNECTED")
                await onEvent(.ended(stopped ?? "DISCONNECTED"))
                throw error
            }
        }
        await onEvent(.ended(stopped ?? "CANCELLED"))
    }

    func answer(sdp: String) async throws {
        guard let organizer, let challenge else { throw Failure.notAdmitted }
        let text = "dd-space-answer-v1:\(spaceId):\(challenge):\(identity.deviceId):\(sdp)"
        let signature = try identity.sign(data: Data(text.utf8))
        try await send(["type": "SPACE_ANSWER", "spaceId": spaceId, "toPeerId": organizer,
                        "sdp": sdp, "signature": signature])
    }

    func sendIce(candidate: String, sdpMid: String?, sdpMLineIndex: Int?) async throws {
        guard let organizer else { throw Failure.notAdmitted }
        var fields: [String: Any] = ["type": "SPACE_ICE_CANDIDATE", "spaceId": spaceId,
                                     "toPeerId": organizer, "candidate": candidate]
        fields["sdpMid"] = sdpMid
        fields["sdpMLineIndex"] = sdpMLineIndex
        try await send(fields)
    }
}
