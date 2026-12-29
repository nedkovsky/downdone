import Foundation

struct SpaceDirectSignal: Sendable, Equatable {
    let transferId: String
    let grantId: String
    let kind: String
    let payload: String
    let mid: String?
    let signatureB64: String

    static func handles(_ type: String) -> Bool { type == "SPACE_TRANSFER_SIGNAL" }

    func encode() throws -> Data {
        var fields = ["type": "SPACE_TRANSFER_SIGNAL", "transfer_id": transferId, "grant_id": grantId,
                      "kind": kind, "payload": payload, "signature_b64": signatureB64]
        fields["mid"] = mid
        let data = try JSONEncoder().encode(fields)
        _ = try Self.decode(data)
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 32768 else { throw Bad.frame }
        let f = try JSONDecoder().decode([String:String].self, from: data)
        guard f.count == (f["mid"] == nil ? 6 : 7), handles(f["type"] ?? ""),
              let id = f["transfer_id"], let grant = f["grant_id"],
              SpaceFileStatus.isValidIdentifier(id, maxBytes: 128),
              SpaceFileStatus.isValidIdentifier(grant, maxBytes: 128),
              let kind = f["kind"], let text = f["payload"], !text.isEmpty, !text.utf8.contains(0),
              let sig = f["signature_b64"], try P2PCrypto.base64UrlDecode(sig).count == 64,
              !text.lowercased().split(whereSeparator: { $0.isWhitespace }).contains("relay")
        else { throw Bad.frame }
        if kind == "ice" {
            guard text.hasPrefix("candidate:"), text.utf8.count <= 2048,
                  !text.contains(where: { $0.isNewline }),
                  f["mid"].map({ SpaceFileStatus.isValidIdentifier($0, maxBytes: 64) }) ?? true
            else { throw Bad.frame }
        } else {
            guard ["offer","answer"].contains(kind), f["mid"] == nil, text.hasPrefix("v=0"),
                  text.contains("a=fingerprint:") else { throw Bad.frame }
        }
        return Self(transferId: id, grantId: grant, kind: kind, payload: text, mid: f["mid"], signatureB64: sig)
    }

    enum Bad: Error { case frame }
}

enum SpaceDirectEvent: Sendable {
    case signal(SpaceDirectSignal), ready, failed
}

/// One dedicated connection per grant. SDP signatures pin the DTLS fingerprints.
/// A fresh signed challenge on the open channel confirms the remote device is live.
actor SpaceDirectLink {
    private let grant: SpaceTransferGrant
    private let identity: SharedSpaceDeviceIdentity
    private let peerKey: String
    private let servers: [String]
    private let emit: @Sendable (SpaceDirectEvent) async -> Void
    private let challenge = UUID().uuidString
    private var transport: (any P2PDataChannelTransport)?
    private var pump: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var closed = false
    private var ready = false
    private var remoteDescription = false
    private var remoteChallenge: String?
    private var candidates = 0
    private var requester: Bool { identity.deviceId == grant.requesterDeviceId }
    private var peer: String { requester ? grant.ownerDeviceId : grant.requesterDeviceId }

    init(grant: SpaceTransferGrant, identity: SharedSpaceDeviceIdentity, peerPublicKeyB64: String,
         iceServers: [String], onEvent: @escaping @Sendable (SpaceDirectEvent) async -> Void) {
        self.grant = grant
        self.identity = identity
        peerKey = peerPublicKeyB64
        servers = iceServers
        emit = onEvent
    }

    private func bytes(_ sender: String, _ kind: String, _ text: String, _ mid: String?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(["dd-space-direct-v1", grant.signatureB64, sender, kind, text, mid ?? ""])
    }

    func start() async {
        guard !closed, transport == nil else { return }
        #if DOWNDONE_WEBRTC_LINKED
        do {
            let label = "downdone-space-direct-v1"
            let pc = try P2PLibDataChannelTransport(iceServers: servers, expectedLabel: label)
            transport = pc
            pump = Task { [weak self] in
                for await event in pc.events {
                    guard !Task.isCancelled else { return }
                    await self?.handle(event)
                }
                await self?.fail()
            }
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                await self?.fail()
            }
            if requester { try pc.startOffer(channelLabel: label) }
        } catch { await fail() }
        #else
        await fail()
        #endif
    }

    func receive(_ signal: SpaceDirectSignal) async {
        guard !closed, signal.transferId == grant.transferId, signal.grantId == grant.grantId else { return }
        if transport == nil { await start() }
        guard let pc = transport else { return }
        do {
            try SharedSpaceCrypto.verifySignature(
                message: bytes(peer, signal.kind, signal.payload, signal.mid),
                signatureB64: signal.signatureB64, publicKeyB64: peerKey)
            if signal.kind == "ice" {
                guard candidates < 128 else { throw SpaceDirectSignal.Bad.frame }
                candidates += 1
                try pc.addRemoteCandidate(candidate: signal.payload, sdpMid: signal.mid)
            } else {
                guard !remoteDescription, signal.kind == (requester ? "answer" : "offer") else { return }
                remoteDescription = true
                try pc.setRemoteDescription(sdp: signal.payload, type: signal.kind)
            }
        } catch { await fail() }
    }

    private func signal(_ kind: String, _ payload: String, _ mid: String?) async throws {
        let sig = try identity.sign(data: bytes(identity.deviceId, kind, payload, mid))
        let frame = SpaceDirectSignal(transferId: grant.transferId, grantId: grant.grantId,
            kind: kind, payload: payload, mid: mid, signatureB64: sig)
        _ = try frame.encode()
        await emit(.signal(frame))
    }

    private func handle(_ event: P2PTransportEvent) async {
        guard !closed, let pc = transport else { return }
        do {
            switch event {
            case let .localDescription(sdp, type): try await signal(type, sdp, nil)
            case let .localCandidate(candidate, mid): try await signal("ice", candidate, mid)
            case .dataChannelOpen:
                try pc.send(JSONEncoder().encode(["challenge", challenge]))
            case .dataChannelMessage(let data):
                guard data.count <= 512, !ready else { throw SpaceDirectSignal.Bad.frame }
                let parts = try JSONDecoder().decode([String].self, from: data)
                guard parts.count == 2 else { throw SpaceDirectSignal.Bad.frame }
                if parts[0] == "challenge", remoteChallenge == nil, UUID(uuidString: parts[1]) != nil {
                    remoteChallenge = parts[1]
                    let proof = try identity.sign(data: bytes(identity.deviceId, "proof", parts[1], challenge))
                    try pc.send(JSONEncoder().encode(["proof", proof]))
                } else if parts[0] == "proof", let remoteChallenge {
                    try SharedSpaceCrypto.verifySignature(message: bytes(peer, "proof", challenge, remoteChallenge),
                        signatureB64: parts[1], publicKeyB64: peerKey)
                    timer?.cancel()
                    ready = true
                    await emit(.ready)
                } else { throw SpaceDirectSignal.Bad.frame }
            case .dataChannelClosed, .error, .connectionStateChanged(.failed), .connectionStateChanged(.closed): await fail()
            default: break
            }
        } catch { await fail() }
    }

    private func fail() async {
        guard !closed else { return }
        close()
        await emit(.failed)
    }

    #if DEBUG
    func interruptTransportForTesting() { transport?.close() }
    #endif

    func close() {
        closed = true
        timer?.cancel()
        pump?.cancel()
        transport?.close()
        transport = nil
    }
}
