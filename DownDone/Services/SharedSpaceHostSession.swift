import CryptoKit
import Foundation

private final class SpaceNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// One authenticated signaling connection. No board or file data travels on this socket.
actor SharedSpaceHostSession {
    typealias DragEvent = SharedSpaceGuestSession.DragEvent

    enum OrganizerDragFinishStatus: String, Sendable {
        case applied
        case conflict
        case denied
    }

    struct OrganizerDragFinishResult: Equatable, Sendable {
        let status: OrganizerDragFinishStatus
        let revision: UInt64?
    }

    struct ActiveDragState: Equatable, Sendable {
        let target: SpaceDrag.Target
        let peerID: String
        let token: String
        let preview: SpaceCursor.Point?
    }

    private final class TokenFloorStore: @unchecked Sendable {
        private let lock = NSLock()
        private var floors: [String: UInt64] = [:]

        func current(for spaceId: String) -> UInt64 {
            lock.withLock { floors[spaceId] ?? 0 }
        }

        func record(_ token: UInt64, for spaceId: String) {
            guard token > 0 else { return }
            lock.withLock {
                if token > (floors[spaceId] ?? 0) {
                    floors[spaceId] = token
                }
            }
        }
    }

    private static let tokenFloorStore = TokenFloorStore()

    private static func currentTokenFloor(for spaceId: String) -> UInt64 {
        tokenFloorStore.current(for: spaceId)
    }

    private static func recordTokenFloor(_ token: UInt64, for spaceId: String) {
        tokenFloorStore.record(token, for: spaceId)
    }

    enum Failure: Error { case registration, handshake, invalidMessage, roomMissing }
    private let socket: URLSessionWebSocketTask
    private let access: SharedSpaceAccessController
    private let organizer: String
    private let organizerIdentity: SharedSpaceDeviceIdentity?
    private let organizerBinding = "local-organizer-\(UUID().uuidString.lowercased())"
    private var invite: SharedSpaceInviteLink
    private var pin: String
    private var failures: [Date] = []
    private var stopped = false

    private init(socket: URLSessionWebSocketTask, access: SharedSpaceAccessController,
                 organizer: String, invite: SharedSpaceInviteLink,
                 identity: SharedSpaceDeviceIdentity? = nil) {
        self.socket = socket
        self.access = access
        self.organizer = organizer
        self.organizerIdentity = identity
        self.invite = invite
        self.downloadSpaceId = invite.spaceId
        self.pin = Self.newPIN()
        self.drags = SpaceDrag(initialToken: Self.currentTokenFloor(for: invite.spaceId))
    }

    private static func newPIN() -> String {
        String(format: "%04d", Int.random(in: 0...9999))
    }

    static func start(created: CreatedSharedSpaceResult, identity: SharedSpaceDeviceIdentity,
                      access: SharedSpaceAccessController, keyStore: any SharedSpaceKeyStore) async throws -> SharedSpaceHostSession {
        let invite = created.inviteLink
        let space = created.document.space
        guard space.organizerDeviceId == identity.deviceId, invite.spaceId == space.spaceId else {
            throw Failure.registration
        }
        let credential = try await register(space: space, origin: invite.originURL, identity: identity, keyStore: keyStore)
        return try await connect(credential, invite: invite, access: access, identity: identity)
    }

    /// Create-only. A racing registration or an existing room must never be overwritten.
    static func register(space: SharedSpace, origin: URL, identity: SharedSpaceDeviceIdentity,
                         keyStore: any SharedSpaceKeyStore) async throws -> SpaceHostCredential {
        guard space.organizerDeviceId == identity.deviceId else { throw Failure.registration }
        var request = URLRequest(url: origin.appendingPathComponent("api/v1/spaces"), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = ["spaceId": space.spaceId, "organizerDeviceId": identity.deviceId,
                                     "organizerPublicKeyB64": identity.publicKeyB64]
        payload["expiresAtMs"] = space.expiresAtMs
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request, delegate: SpaceNoRedirect())
        guard (response as? HTTPURLResponse)?.statusCode == 201, response.url == request.url,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              body["spaceId"] as? String == space.spaceId,
              let token = body["hostToken"] as? String, token.utf8.count == 43
        else { throw Failure.registration }
        let credential = SpaceHostCredential(origin: origin, spaceId: space.spaceId,
                                              organizer: identity.deviceId, token: token)
        try keyStore.storeHostCredential(credential)
        return credential
    }

    static func control(_ action: SharedSpacesManager.HostedAction, credential: SpaceHostCredential) async throws -> SpaceState {
        var url = credential.origin.appendingPathComponent("api/v1/spaces").appendingPathComponent(credential.spaceId)
        if action != .delete { url.appendPathComponent(action.rawValue) }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = action == .delete ? "DELETE" : "POST"
        request.setValue("Bearer " + credential.token, forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request, delegate: SpaceNoRedirect())
        guard let http = response as? HTTPURLResponse, http.url == url,
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw Failure.registration }
        if action == .reopen, http.statusCode == 404, body["error"] as? String == "SPACE_NOT_FOUND" {
            throw Failure.roomMissing
        }
        guard http.statusCode == 200 else { throw Failure.registration }
        if action == .delete {
            guard body["ok"] as? Bool == true else { throw Failure.invalidMessage }
            return .closed
        }
        guard let raw = body["state"] as? String, let state = SpaceState(rawValue: raw),
              state == .active || state == .paused,
              action != .pause || state == .paused, action != .reopen || state == .active,
              action != .save || body["expiresAtMs"] is NSNull else { throw Failure.invalidMessage }
        return state
    }

    static func connect(_ credential: SpaceHostCredential, invite: SharedSpaceInviteLink,
                        access: SharedSpaceAccessController,
                        identity: SharedSpaceDeviceIdentity? = nil) async throws -> SharedSpaceHostSession {
        let session = URLSession(configuration: .ephemeral)
        guard invite.spaceId == credential.spaceId, invite.originURL == credential.origin,
              identity == nil || identity?.deviceId == credential.organizer,
              var endpoint = URLComponents(url: invite.originURL, resolvingAgainstBaseURL: false)
        else { throw Failure.registration }
        endpoint.scheme = endpoint.scheme == "https" ? "wss" : "ws"
        endpoint.path = "/ws/v1/spaces"
        guard let url = endpoint.url else { throw Failure.registration }
        let socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 128 * 1024
        let host = SharedSpaceHostSession(socket: socket, access: access,
                                          organizer: credential.organizer, invite: invite,
                                          identity: identity)
        socket.resume()
        do {
            try await host.authenticate(credential.token)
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
        iceServers = P2PIceServerPolicy.parseIceServersFromJSON(ready["iceServers"])
        guard ready["type"] as? String == "SPACE_HOST_OK",
              ready["spaceId"] as? String == invite.spaceId,
              ready["organizerDeviceId"] as? String == organizer else { throw Failure.handshake }
    }

    func invitation() -> (SharedSpaceInviteLink, String) { (invite, pin) }

    /// Manual requests are scoped to a single socket challenge, never a display name.
    struct PendingRequest: Sendable {
        let requestId: String
        let deviceId: String
        let displayName: String
        fileprivate let publicKeyB64: String
        fileprivate let remember: Bool
    }

    private(set) var manualApproval = false
    private(set) var pendingRequests: [PendingRequest] = []
    private var guests: [String: String] = [:]
    private var notify: (@MainActor @Sendable () -> Void)?

    func setManualApproval(_ enabled: Bool) {
        // Changing this setting never implicitly approves outstanding requests.
        manualApproval = enabled
    }

    func revoke(deviceId: String, rotateInvitation: Bool = true) async throws {
        try access.denyOrRevokeMember(spaceId: invite.spaceId, actorDeviceId: organizer,
                                      targetDeviceId: deviceId, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
        closeChannel(deviceId)
        guests[deviceId] = nil
        if let doc = try? access.authorizedDocument(spaceId: invite.spaceId, requesterDeviceId: organizer,
                                                    nowMs: Int64(Date().timeIntervalSince1970 * 1000)) {
            updateCursorGeneration(doc.space.accessGeneration)
            syncFileStatusIndex(doc, forceGenerationReset: true)
            publishChanges(doc.space.catalogRevision, sender: nil, senderDocument: nil)
        }
        do {
            try await send(["type": "SPACE_REVOKE_PEER", "peerId": deviceId])
            if rotateInvitation { try await rotate() }
        } catch {
            stop()
            throw error
        }
        await notify?()
    }

    func rotate() async throws {
        invite = try access.rotateInvite(spaceId: invite.spaceId, actorDeviceId: organizer,
                                         originURL: invite.originURL, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
        let old = pin
        repeat { pin = Self.newPIN() } while pin == old
        failures.removeAll()
        let obsolete = pendingRequests
        pendingRequests.removeAll()
        for request in obsolete {
            try await reject(id: request.deviceId, nonce: request.requestId)
        }
        if !obsolete.isEmpty { await notify?() }
    }

    private func signedDevice(_ msg: [String: Any], id: String, nonce: String, key: String,
                              purpose: String, invitation: String) -> Bool {
        guard msg["spaceId"] as? String == invite.spaceId, msg["inviteId"] as? String == invitation,
              msg["membership"] as? String == purpose, let encoded = msg["signature"] as? String,
              let bytes = try? P2PCrypto.base64UrlDecode(encoded),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: bytes),
              let raw = try? P2PCrypto.base64UrlDecode(key),
              let publicKey = try? P256.Signing.PublicKey(x963Representation: raw) else { return false }
        let text = "dd-space-device-v1:\(purpose):\(invite.spaceId):\(invitation):\(nonce):\(id):\(key)"
        return publicKey.isValidSignature(signature, for: Data(text.utf8))
    }

    private func returningRole(_ msg: [String: Any], id: String, nonce: String) -> SpaceRole? {
        guard let key = msg["publicKeyB64"] as? String, id != organizer,
              signedDevice(msg, id: id, nonce: nonce, key: key, purpose: "resume", invitation: "resume"),
              let doc = try? access.authorizedDocument(spaceId: invite.spaceId, requesterDeviceId: id,
                  nowMs: Int64(Date().timeIntervalSince1970 * 1000)),
              let member = doc.members.first(where: { $0.deviceId == id }),
              !member.isTemporaryGuest, member.publicKeyB64 == key, member.role != .organizer else { return nil }
        return member.role
    }

    private func verify(_ msg: [String: Any], id: String, nonce: String) -> PendingRequest? {
        let now = Date()
        let limits = SharedSpaceLimits.current
        failures.removeAll { now.timeIntervalSince($0) >= Double(limits.inviteRateLimitWindowSeconds) }
        guard failures.count < limits.inviteRateLimitMaxAttempts,
              msg["spaceId"] as? String == invite.spaceId,
              msg["inviteId"] as? String == invite.inviteId,
              let key = msg["publicKeyB64"] as? String,
              let name = msg["displayName"] as? String,
              let proof = msg["proof"] as? String, proof.utf8.count == 43 else { return nil }
        do {
            let box = try AES.GCM.SealedBox(combined: P2PCrypto.base64UrlDecode(proof))
            let aad = "dd-space-pin-v1:\(invite.spaceId):\(invite.inviteId):\(nonce):\(id):\(key)"
            let clear = try AES.GCM.open(box, using: SymmetricKey(data: invite.secretBytes),
                                         authenticating: Data(aad.utf8))
            guard clear == Data(pin.utf8) else {
                failures.append(now)
                return nil
            }
            try SharedSpaceValidator.validateIdentifier(id, field: "device_id")
            let bytes = try P2PCrypto.base64UrlDecode(key)
            guard id != organizer, P2PCrypto.base64UrlEncode(bytes) == key else { return nil }
            _ = try P256.Signing.PublicKey(x963Representation: bytes)
            let remember = msg["membership"] != nil
            if remember && !signedDevice(msg, id: id, nonce: nonce, key: key,
                                         purpose: "enroll", invitation: invite.inviteId) { return nil }
            return PendingRequest(requestId: nonce, deviceId: id,
                                  displayName: try SharedSpaceValidator.validateDeviceName(name),
                                  publicKeyB64: key, remember: remember)
        } catch { return nil }
    }

    private func takeRequest(_ requestId: String) throws -> PendingRequest {
        guard let index = pendingRequests.firstIndex(where: { $0.requestId == requestId }) else {
            throw Failure.invalidMessage
        }
        return pendingRequests.remove(at: index)
    }

    func approve(requestId: String, role: SpaceRole = .member) async throws {
        guard role == .member || role == .viewer else { throw Failure.invalidMessage }
        let request = try takeRequest(requestId)
        try await admit(request, role: role, reportDenial: true)
    }

    func deny(requestId: String) async throws {
        let request = try takeRequest(requestId)
        try await reject(id: request.deviceId, nonce: requestId)
        await notify?()
    }

    private func reject(id: String, nonce: String) async throws {
        try await send(["type": "SPACE_DENY_PEER", "peerId": id, "requestId": nonce])
    }

    private func admit(_ request: PendingRequest, role: SpaceRole = .member, reportDenial: Bool = false) async throws {
        let id = request.deviceId
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        // Revalidate membership, capacity, expiry and invitation at decision time.
        do {
            _ = try access.submitJoinRequest(spaceId: invite.spaceId, inviteId: invite.inviteId,
                providedSecretHashHex: invite.inviteSecretHashHex, deviceId: id,
                publicKeyB64: request.publicKeyB64, displayName: request.displayName,
                isTemporaryGuest: !request.remember, nowMs: ms)
            try access.admitPendingMember(spaceId: invite.spaceId, actorDeviceId: organizer,
                                          targetDeviceId: id, assignedRole: role, nowMs: ms)
            fileIndexDirty = true
        } catch {
            try await reject(id: id, nonce: request.requestId)
            await notify?()
            if reportDenial { throw error }
            return
        }
        if !request.remember { guests[id] = request.requestId }
        do {
            try await send(["type": "SPACE_ADMIT_PEER", "peerId": id,
                            "requestId": request.requestId, "role": role.rawValue])
        } catch {
            disconnect(id, nonce: request.requestId)
            throw error
        }
        startChannel(id, nonce: request.requestId)
        await notify?()
    }

    private func disconnect(_ id: String, nonce: String) {
        pendingRequests.removeAll { $0.requestId == nonce && $0.deviceId == id }
        if channels[id]?.nonce == nonce { closeChannel(id) }
        guard guests[id] == nonce else { return }
        guests[id] = nil
        try? access.leaveSpace(spaceId: invite.spaceId, actorDeviceId: id,
                               nowMs: Int64(Date().timeIntervalSince1970 * 1000))
        if let doc = try? access.authorizedDocument(spaceId: invite.spaceId, requesterDeviceId: organizer,
                                                    nowMs: Int64(Date().timeIntervalSince1970 * 1000)) {
            updateCursorGeneration(doc.space.accessGeneration)
            syncFileStatusIndex(doc, forceGenerationReset: true)
        }
    }

    func run(onChange: @escaping @MainActor @Sendable () -> Void) async throws {
        notify = onChange
        defer { stop() }
        while !Task.isCancelled {
            let msg = try await receive()
            if msg["type"] as? String == "SPACE_CLOSED" { return }
            if let sender = msg["fromPeerId"] as? String, let channel = channels[sender] {
                do { try handleSignal(msg, from: sender, channel: channel) }
                catch { closeChannel(sender) }
                continue
            }
            guard let id = msg["peerId"] as? String, let nonce = msg["requestId"] as? String else { continue }
            if msg["type"] as? String == "SPACE_PEER_LEFT" {
                disconnect(id, nonce: nonce)
                await onChange()
                continue
            }
            guard msg["type"] as? String == "SPACE_JOIN_REQUEST" else { continue }
            if msg["membership"] as? String == "resume" {
                if let role = returningRole(msg, id: id, nonce: nonce) {
                    try await send(["type": "SPACE_ADMIT_PEER", "peerId": id,
                                    "requestId": nonce, "role": role.rawValue])
                    startChannel(id, nonce: nonce)
                } else {
                    try await reject(id: id, nonce: nonce)
                }
                continue
            }
            guard let request = verify(msg, id: id, nonce: nonce) else {
                try await reject(id: id, nonce: nonce)
                continue
            }
            if manualApproval {
                pendingRequests.append(request)
                try await send(["type": "SPACE_APPROVAL_PENDING", "peerId": id, "requestId": nonce])
                await onChange()
            } else {
                try await admit(request)
            }
        }
    }

    private struct Channel {
        let nonce: String
        let transport: any P2PDataChannelTransport
        var candidates: [(String, String?)] = []
        var verified = false
        var verifiedKey: String?
        var catalogVersion: Int?
        var nextOffset: Int?
        var sentGeneration: UInt64?
        var sentRevision: UInt64?
        var sentSequence: UInt64?
        var notifiedRevision: UInt64?
        var dragSubscribed = false
        var zoneDragSubscribed = false
        var lastPreview: UInt64?
        var cursorBinding: SpaceCursor.Binding?
        var cursorTask: Task<Void, Never>?
        var directSubscribed = false
        var transferSubscribed = false
        var fileStatusSubscribed = false
        var fileStatusCheckSessionId: String?
        var fileStatusGeneration: UInt64?
        var fileStatusPendingSnapshot: PendingStatusSnapshot?
        var fileStatusQueue: [Data] = []
        var fileStatusQueueHead = 0
        var fileStatusQueueBytes = 0
        var fileStatusNeedsResync = false
        var fileStatusMaxFrameBytes = SpaceFileStatus.Limits.maxFrameBytes
    }
    private struct PendingStatusSnapshot {
        let snapshotId: UInt64
        let statusSeq: UInt64
        let accessGeneration: UInt64
        let entries: [SpaceFileStatus.PublicEntry]
        let pageRanges: [Range<Int>]
        var nextPageIndex: Int
    }
    private var channels: [String: Channel] = [:]
    private var iceServers: [String] = []
    private var fileAvailabilityTracker = SharedSpaceFileAvailabilityTracker(organizerOnline: true)
    private var cachedFileIndex: SpaceFileCatalogIndex?
    private var cachedIndexRevision: UInt64?
    private var cachedIndexGeneration: UInt64?
    private var fileIndexDirty = true
    private var fileStatusSeq: UInt64 = 0
    private var fileStatusNextSnapshotId: UInt64 = 0
    private var lastPublicFileStatuses: [String: SpaceFileStatus.PublicEntry] = [:]
    private var fileStatusMetricsState = SpaceFileStatusHostMetrics()
    private var fileStatusHandler: (@Sendable (SpaceFileStatusEvent) -> Void)?
    private var organizerCheckSessionId: String?
    private var organizerFileSource: any SpaceLocalFileSource = SystemSpaceLocalFileSource()
    private var organizerBindingsProvider: (@Sendable (String) throws -> [SpaceLocalFileBinding])?
    private var organizerItemCheckEpoch: [String: UInt64] = [:]
    private var organizerItemCheckSeq: [String: UInt64] = [:]
    private var organizerVerifyTask: Task<Void, Never>?
    private var organizerVerifyGeneration: UInt64?
    private var usedCheckSessionIds: Set<String> = []

    // Only a complete authorized snapshot may enroll a peer. The session actor
    // serializes cursor delivery with revocation, replacement and shutdown.
    private var drags: SpaceDrag
    private var dragRoomExpiry: UInt64?
    private var organizerLastPreview: UInt64?
    private var organizerDragGeneration: UInt64?
    private var dragHandler: (@Sendable (DragEvent) -> Void)?
    private var cursorRelay = SpaceCursor.Relay()
    private var cursorGeneration: UInt64?
    private var cursorOwner: SpaceCursor.Binding?
    private var cursorOwnerSequence: UInt64 = 0
    private var cursorReceiver = SpaceCursor.Receiver()
    private var cursorWake: Task<Void, Never>?
    private var cursorDeadline: UInt64?
    private var cursorHandler: (@Sendable (String, SpaceCursor.Frame?) -> Void)?

    func setCursorHandler(_ handler: (@Sendable (String, SpaceCursor.Frame?) -> Void)?) {
        cursorHandler = handler
    }

    func setDragHandler(_ handler: (@Sendable (DragEvent) -> Void)?) {
        dragHandler = handler
    }

    @discardableResult
    func publishCursor(_ point: SpaceCursor.Point?) -> Bool {
        guard let owner = cursorOwner, cursorRelay.active(owner),
              point?.valid != false, cursorOwnerSequence < SpaceCursor.maxCounter else { return false }
        cursorOwnerSequence += 1
        guard let bytes = SpaceCursor.Frame(seq: cursorOwnerSequence, point: point, identity: nil).encoded() else { return false }
        routeCursor(bytes, from: owner)
        return cursorRelay.active(owner)
    }

    private func updateCursorGeneration(_ generation: UInt64) {
        guard cursorGeneration != generation else { return }
        let previous = cursorGeneration
        cursorGeneration = generation
        // Transitioning from nil to the initial generation must preserve any drag
        // the organizer already started before the first guest synchronized.
        if previous != nil {
            for lease in drags.clear() { releaseDrag(lease) }
            organizerLastPreview = nil
            organizerDragGeneration = nil
            for id in Array(channels.keys) {
                channels[id]?.dragSubscribed = false
                channels[id]?.zoneDragSubscribed = false
            }
        }
        cursorRelay.clear()
        cursorOwner = nil
        for id in cursorReceiver.expire(at: UInt64.max) { cursorHandler?(id, nil) }
        scheduleCursors()
    }

    private func enableCursors(_ id: String, document doc: SharedSpaceDocument) {
        let room = invite.spaceId, generation = doc.space.accessGeneration
        guard let ch = channels[id], ch.verified, ch.catalogVersion == 2, ch.nextOffset == nil,
              let transport = ch.transport as? any SpaceCursorTransport,
              let peer = doc.members.first(where: { $0.deviceId == id && $0.status == .approved &&
                  $0.accessGeneration == generation && $0.publicKeyB64 == ch.verifiedKey && $0.role != .organizer }),
              let owner = doc.members.first(where: { $0.deviceId == organizer && $0.status == .approved &&
                  $0.accessGeneration == generation && $0.role == .organizer }) else { return }
        let expiry = doc.space.expiresAtMs.map { limit in
            SpaceCursor.now + UInt64(max(0, limit - Int64(Date().timeIntervalSince1970 * 1000)))
        }
        dragRoomExpiry = expiry
        cursorRelay.activate(room: room, generation: generation, expiresAt: expiry)
        if cursorOwner.map({ cursorRelay.active($0) }) != true {
            cursorOwner = cursorRelay.admit(peerID: organizer, name: owner.displayName,
                                           canWrite: true, room: room, generation: generation)
        }
        if let binding = ch.cursorBinding, cursorRelay.active(binding) { return }
        do { try transport.enableCursorChannel(initiator: false) } catch { return }
        guard let binding = cursorRelay.admit(peerID: id, name: peer.displayName,
                                              canWrite: peer.role == .member, room: room, generation: generation) else { return }
        channels[id]?.cursorBinding = binding
        if ch.cursorTask != nil { return }
        let nonce = ch.nonce
        channels[id]?.cursorTask = Task { [weak self] in
            for await bytes in transport.cursorMessages {
                guard !Task.isCancelled, let self else { return }
                await self.receiveCursor(bytes, id: id, nonce: nonce)
            }
            await self?.detachCursor(id, nonce: nonce)
        }
    }

    private func receiveCursor(_ bytes: Data, id: String, nonce: String) {
        guard let ch = channels[id], ch.nonce == nonce, ch.nextOffset == nil, ch.catalogVersion == 2,
              let binding = ch.cursorBinding else { return }
        if ch.dragSubscribed, drags.lease(for: nonce) != nil,
           let frame = SpaceDrag.PreviewFrame.decode(bytes) {
            previewDrag(frame, id: id, channel: ch)
            return
        }
        routeCursor(bytes, from: binding)
    }

    private func routeCursor(_ bytes: Data, from binding: SpaceCursor.Binding) {
        if let delivery = cursorRelay.receive(bytes, from: binding, at: SpaceCursor.now) {
            deliverCursor(delivery)
        }
        scheduleCursors()
    }

    private func deliverCursor(_ delivery: SpaceCursor.Delivery) {
        guard let data = delivery.frame.encoded(), let author = delivery.frame.identity else { return }
        for target in delivery.recipients where cursorRelay.active(target) {
            if target == cursorOwner {
                if let frame = cursorReceiver.receive(data, selfID: organizer, at: SpaceCursor.now) {
                    cursorHandler?(author.peerID, frame.point == nil ? nil : frame)
                }
            } else if let ch = channels[target.peerID], ch.cursorBinding == target, ch.nextOffset == nil, ch.catalogVersion == 2,
                      let transport = ch.transport as? any SpaceCursorTransport {
                _ = transport.sendCursor(data)
            }
        }
    }

    // Reliable grant/release barriers bracket lossy, world-space previews.
    private func dragEvent(_ status: String, target: SpaceDrag.Target, peer: String, token: UInt64) {
        guard let bytes = SpaceDrag.EventFrame(status: status, target: target, peerID: peer, token: token).encoded() else {
            return
        }
        if status != "denied" || peer == organizer {
            dragHandler?(DragEvent(status: status, target: target, peerID: peer,
                                   token: String(token), point: nil))
        }
        if status == "denied" && peer == organizer { return }
        var failed: [(String, String)] = []
        for (id, ch) in channels where ch.dragSubscribed && (!target.isExtended || ch.zoneDragSubscribed) && (status != "denied" || id == peer) {
            do { try ch.transport.send(bytes) }
            catch { failed.append((id, ch.nonce)) }
        }
        // Close failed channels only after healthy subscribers receive the current barrier frame,
        // ensuring granted always precedes released on every remaining observer.
        for (id, nonce) in failed where channels[id]?.nonce == nonce {
            closeChannel(id)
        }
    }

    private func releaseDrag(_ lease: SpaceDrag.Lease) {
        if lease.binding == organizerBinding {
            organizerLastPreview = nil
            organizerDragGeneration = nil
            dragEvent("released", target: lease.target, peer: organizer, token: lease.token)
            return
        }
        guard let id = channels.first(where: { $0.value.nonce == lease.binding })?.key else { return }
        channels[id]?.lastPreview = nil
        dragEvent("released", target: lease.target, peer: id, token: lease.token)
    }

    private func expireDrags(_ now: UInt64) {
        let expired = dragRoomExpiry.map { now >= $0 } == true ? drags.clear() : drags.expire(at: now)
        for lease in expired { releaseDrag(lease) }
    }

    private static func resolveDragTarget(_ request: SpaceDrag.BeginRequest, in doc: SharedSpaceDocument) -> (SpaceDrag.Target, String)? {
        switch request.target {
        case .zone(let zoneID):
            guard request.parentRevision == nil,
                  let zone = doc.canvasZone(zoneID),
                  zone.boardPosition.isValidCanvasFrame,
                  String(zone.revision) == request.revision else { return nil }
            return (.zone(zone.zoneId), String(zone.revision))
        case .card(let itemID, parent: let expectedParent):
            guard let item = doc.items.first(where: { $0.itemId == itemID && !$0.deleted && $0.boardPosition != nil }),
                  item.zoneId == expectedParent,
                  String(item.revision) == request.revision else { return nil }
            if let parentID = item.zoneId {
                guard let parentRevision = request.parentRevision,
                      let zone = doc.canvasZone(parentID),
                      zone.boardPosition.isValidCanvasFrame,
                      String(zone.revision) == parentRevision else { return nil }
                return (.card(item.itemId, parent: zone.zoneId), "\(item.revision):\(zone.revision)")
            }
            guard request.parentRevision == nil else { return nil }
            return (.card(item.itemId, parent: nil), String(item.revision))
        }
    }

    private func handleDrag(_ type: String, _ request: [String: Any], id: String, channel: Channel) throws {
        guard channel.catalogVersion == 2, channel.nextOffset == nil,
              let binding = channel.cursorBinding, cursorRelay.active(binding),
              channel.sentGeneration == cursorGeneration else { return }
        if type == "SPACE_DRAG_SUBSCRIBE" {
            guard let sub = SpaceDrag.SubscribeRequest.decode(request) else { return }
            channels[id]?.dragSubscribed = true
            channels[id]?.zoneDragSubscribed = (sub.zoneDragVersion == 1)
            // A legacy subscription cannot finish an extended lease. Release it
            // immediately so stale previews cannot keep a zone locked.
            if sub.zoneDragVersion == nil, drags.lease(for: channel.nonce)?.target.isExtended == true,
               let lease = drags.cancel(binding: channel.nonce) {
                releaseDrag(lease)
                scheduleCursors()
            }
            return
        }
        guard channel.dragSubscribed else { return }
        let now = SpaceCursor.now
        expireDrags(now)
        guard let activeCh = channels[id], activeCh.nonce == channel.nonce, activeCh.dragSubscribed else { return }
        if type == "SPACE_DRAG_CANCEL" {
            if let cancel = SpaceDrag.CancelRequest.decode(request),
               let lease = drags.lease(for: activeCh.nonce),
               cancel.token == lease.token,
               let released = drags.cancel(binding: activeCh.nonce) {
                releaseDrag(released)
                scheduleCursors()
            }
            return
        }
        guard type == "SPACE_DRAG_BEGIN",
              let begin = SpaceDrag.BeginRequest.decode(request, allowExtended: activeCh.zoneDragSubscribed) else { return }
        let doc = try access.authorizedDocument(spaceId: invite.spaceId, requesterDeviceId: id,
                                                nowMs: Int64(Date().timeIntervalSince1970 * 1000))
        if doc.space.accessGeneration != cursorGeneration {
            updateCursorGeneration(doc.space.accessGeneration)
            return
        }
        let isMember = doc.space.accessGeneration == activeCh.sentGeneration &&
            doc.members.contains {
                $0.deviceId == id &&
                    $0.status == .approved &&
                    $0.accessGeneration == doc.space.accessGeneration &&
                    $0.publicKeyB64 == activeCh.verifiedKey &&
                    $0.role == .member
            }
        var expired: [SpaceDrag.Lease] = []
        let resolved = isMember ? Self.resolveDragTarget(begin, in: doc) : nil
        let grantTime = SpaceCursor.now
        let lease: SpaceDrag.Lease?
        if let (target, version) = resolved {
            lease = drags.begin(binding: activeCh.nonce, writer: true, target: target,
                                version: version, at: grantTime, expired: &expired)
        } else {
            expired += drags.expire(at: grantTime)
            lease = nil
        }
        for old in expired { releaseDrag(old) }
        if let lease {
            Self.recordTokenFloor(lease.token, for: invite.spaceId)
        }
        dragEvent(lease == nil ? "denied" : "granted",
                  target: lease?.target ?? begin.target,
                  peer: id,
                  token: lease?.token ?? 0)
        scheduleCursors()
    }

    private func previewDrag(_ frame: SpaceDrag.PreviewFrame, id: String, channel: Channel) {
        let now = SpaceCursor.now
        guard dragRoomExpiry.map({ now < $0 }) ?? true,
              channel.lastPreview.map({ now >= $0 + SpaceCursor.interval }) ?? true,
              let lease = drags.update(binding: channel.nonce, token: frame.token, sequence: frame.sequence,
                                       point: frame.point, at: now),
              let data = frame.encoded() else { return }
        channels[id]?.lastPreview = now
        dragHandler?(DragEvent(status: "preview", target: lease.target, peerID: id,
                               token: String(lease.token), point: frame.point))
        for (other, ch) in channels where other != id && ch.dragSubscribed &&
            (!lease.target.isExtended || ch.zoneDragSubscribed) && ch.nextOffset == nil {
            _ = (ch.transport as? any SpaceCursorTransport)?.sendCursor(data)
        }
        scheduleCursors()
    }

    private func beginOrganizerDragRequest(_ begin: SpaceDrag.BeginRequest) -> String? {
        guard !stopped, let identity = organizerIdentity, identity.deviceId == organizer else {
            dragEvent("denied", target: begin.target, peer: organizer, token: 0)
            return nil
        }
        let now = SpaceCursor.now
        expireDrags(now)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard let doc = try? access.authorizedDocument(spaceId: invite.spaceId, requesterDeviceId: organizer, nowMs: nowMs),
              doc.space.spaceId == invite.spaceId,
              doc.space.organizerDeviceId == organizer,
              doc.members.contains(where: {
                  $0.deviceId == organizer &&
                      $0.publicKeyB64 == identity.publicKeyB64 &&
                      $0.role == .organizer &&
                      $0.status == .approved &&
                      $0.accessGeneration == doc.space.accessGeneration
              }) else {
            for lease in drags.clear() { releaseDrag(lease) }
            dragEvent("denied", target: begin.target, peer: organizer, token: 0)
            scheduleCursors()
            return nil
        }
        dragRoomExpiry = doc.space.expiresAtMs.map { limit in
            SpaceCursor.now + UInt64(max(0, limit - nowMs))
        }
        updateCursorGeneration(doc.space.accessGeneration)
        var expired: [SpaceDrag.Lease] = []
        let resolved = Self.resolveDragTarget(begin, in: doc)
        let grantTime = SpaceCursor.now
        let lease: SpaceDrag.Lease?
        if dragRoomExpiry.map({ grantTime < $0 }) ?? true,
           let (target, version) = resolved {
            lease = drags.begin(binding: organizerBinding, writer: true, target: target,
                                version: version, at: grantTime, expired: &expired)
        } else {
            expired += drags.expire(at: grantTime)
            lease = nil
        }
        for old in expired { releaseDrag(old) }
        if let lease {
            Self.recordTokenFloor(lease.token, for: invite.spaceId)
            organizerDragGeneration = doc.space.accessGeneration
            dragEvent("granted", target: lease.target, peer: organizer, token: lease.token)
            scheduleCursors()
            return String(lease.token)
        }
        dragEvent("denied", target: begin.target, peer: organizer, token: 0)
        scheduleCursors()
        return nil
    }

    func beginOrganizerDrag(itemId: String, revision: UInt64,
                            zoneId: String? = nil, zoneRevision: UInt64? = nil) -> String? {
        guard (zoneId != nil) == (zoneRevision != nil) else { return nil }
        let target: SpaceDrag.Target = .card(itemId, parent: zoneId)
        guard target.valid else { return nil }
        let begin = SpaceDrag.BeginRequest(
            target: target,
            revision: String(revision),
            parentRevision: zoneRevision.map(String.init)
        )
        return beginOrganizerDragRequest(begin)
    }

    func beginOrganizerDrag(_ item: SpaceItem, parentZone: SpaceCanvasZone? = nil) -> String? {
        if let zoneId = item.zoneId {
            guard let zone = parentZone, zone.zoneId == zoneId else { return nil }
            return beginOrganizerDrag(itemId: item.itemId, revision: item.revision,
                                      zoneId: zone.zoneId, zoneRevision: zone.revision)
        }
        guard parentZone == nil else { return nil }
        return beginOrganizerDrag(itemId: item.itemId, revision: item.revision)
    }

    func beginOrganizerZoneDrag(zoneId: String, revision: UInt64) -> String? {
        guard revision >= 1, SpaceDrag.isValidIdentifier(zoneId) else { return nil }
        let begin = SpaceDrag.BeginRequest(target: .zone(zoneId), revision: String(revision), parentRevision: nil)
        return beginOrganizerDragRequest(begin)
    }

    func beginOrganizerZoneDrag(_ zone: SpaceCanvasZone) -> String? {
        beginOrganizerZoneDrag(zoneId: zone.zoneId, revision: zone.revision)
    }

    @discardableResult
    func previewOrganizerDrag(token: String, point: SpaceCursor.Point) -> Bool {
        guard !stopped, point.valid, let parsedToken = SpaceDrag.parseCounter(token) else { return false }
        let normalized = SpaceCursor.Point(x: point.x == 0 ? 0 : point.x, y: point.y == 0 ? 0 : point.y)
        let now = SpaceCursor.now
        if dragRoomExpiry.map({ now >= $0 }) == true {
            expireDrags(now)
            scheduleCursors()
            return false
        }
        guard organizerLastPreview.map({ now >= $0 + SpaceCursor.interval }) ?? true,
              let current = drags.lease(for: organizerBinding),
              current.token == parsedToken,
              current.sequence < SpaceCursor.maxCounter else { return false }
        let nextSeq = current.sequence + 1
        guard let lease = drags.update(binding: organizerBinding, token: parsedToken,
                                       sequence: nextSeq, point: normalized, at: now),
              let data = SpaceDrag.PreviewFrame(token: parsedToken, sequence: nextSeq, point: normalized).encoded() else {
            return false
        }
        organizerLastPreview = now
        dragHandler?(DragEvent(status: "preview", target: lease.target, peerID: organizer,
                               token: token, point: normalized))
        for (_, ch) in channels where ch.dragSubscribed &&
            (!lease.target.isExtended || ch.zoneDragSubscribed) &&
            ch.nextOffset == nil && ch.sentGeneration == cursorGeneration {
            _ = (ch.transport as? any SpaceCursorTransport)?.sendCursor(data)
        }
        scheduleCursors()
        return true
    }

    @discardableResult
    func cancelOrganizerDrag(token: String) -> Bool {
        guard !stopped, let parsedToken = SpaceDrag.parseCounter(token) else { return false }
        expireDrags(SpaceCursor.now)
        guard let lease = drags.lease(for: organizerBinding), lease.token == parsedToken,
              let released = drags.cancel(binding: organizerBinding) else {
            scheduleCursors()
            return false
        }
        releaseDrag(released)
        scheduleCursors()
        return true
    }

    private func finishOrganizerDragTarget(
        token: String,
        target: SpaceDrag.Target,
        version: String,
        point: SpaceCursor.Point
    ) async -> OrganizerDragFinishResult {
        guard !stopped, let identity = organizerIdentity, identity.deviceId == organizer,
              let parsedToken = SpaceDrag.parseCounter(token), target.valid, !version.isEmpty else {
            return OrganizerDragFinishResult(status: .denied, revision: nil)
        }
        let now = SpaceCursor.now
        expireDrags(now)
        let expectedGen = organizerDragGeneration
        let normalized = SpaceCursor.Point(x: point.x == 0 ? 0 : point.x, y: point.y == 0 ? 0 : point.y)
        switch drags.finish(binding: organizerBinding, token: parsedToken, target: target,
                            version: version, point: normalized, at: now) {
        case .ignored:
            scheduleCursors()
            return OrganizerDragFinishResult(status: .denied, revision: nil)
        case .rollback(let lease):
            releaseDrag(lease)
            scheduleCursors()
            return OrganizerDragFinishResult(status: .denied, revision: nil)
        case .commit(let lease, let commitPoint):
            releaseDrag(lease)
            scheduleCursors()
            guard let expectedGen, expectedGen == cursorGeneration else {
                return OrganizerDragFinishResult(status: .denied, revision: nil)
            }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            do {
                let outcome = try access.applyOrganizerDragCommit(
                    spaceId: invite.spaceId,
                    organizerIdentity: identity,
                    target: target,
                    expectedVersion: version,
                    expectedGeneration: expectedGen,
                    worldOrigin: SpaceCanvasPoint(x: commitPoint.x, y: commitPoint.y),
                    nowMs: nowMs
                )
                switch outcome {
                case .applied(let rev):
                    publishChanges(rev, sender: nil, senderDocument: nil)
                    await notify?()
                    return OrganizerDragFinishResult(status: .applied, revision: rev)
                case .conflict(let rev):
                    return OrganizerDragFinishResult(status: .conflict, revision: rev)
                case .denied:
                    return OrganizerDragFinishResult(status: .denied, revision: nil)
                }
            } catch {
                return OrganizerDragFinishResult(status: .denied, revision: nil)
            }
        }
    }

    func finishOrganizerDrag(token: String, itemId: String, revision: UInt64,
                             point: SpaceCursor.Point,
                             zoneId: String? = nil, zoneRevision: UInt64? = nil) async -> OrganizerDragFinishResult {
        guard (zoneId != nil) == (zoneRevision != nil) else {
            return OrganizerDragFinishResult(status: .denied, revision: nil)
        }
        let version: String
        if let zoneRevision {
            guard zoneRevision >= 1 else {
                return OrganizerDragFinishResult(status: .denied, revision: nil)
            }
            version = "\(revision):\(zoneRevision)"
        } else {
            version = String(revision)
        }
        return await finishOrganizerDragTarget(
            token: token,
            target: .card(itemId, parent: zoneId),
            version: version,
            point: point
        )
    }

    func finishOrganizerDrag(_ item: SpaceItem, parentZone: SpaceCanvasZone? = nil,
                             token: String, point: SpaceCursor.Point) async -> OrganizerDragFinishResult {
        if let zoneId = item.zoneId {
            guard let zone = parentZone, zone.zoneId == zoneId else {
                return OrganizerDragFinishResult(status: .denied, revision: nil)
            }
            return await finishOrganizerDrag(token: token, itemId: item.itemId, revision: item.revision,
                                             point: point, zoneId: zone.zoneId, zoneRevision: zone.revision)
        }
        guard parentZone == nil else {
            return OrganizerDragFinishResult(status: .denied, revision: nil)
        }
        return await finishOrganizerDrag(token: token, itemId: item.itemId, revision: item.revision, point: point)
    }

    func finishOrganizerZoneDrag(token: String, zoneId: String, revision: UInt64,
                                 point: SpaceCursor.Point) async -> OrganizerDragFinishResult {
        guard revision >= 1 else {
            return OrganizerDragFinishResult(status: .denied, revision: nil)
        }
        return await finishOrganizerDragTarget(
            token: token,
            target: .zone(zoneId),
            version: String(revision),
            point: point
        )
    }

    func finishOrganizerZoneDrag(_ zone: SpaceCanvasZone, token: String,
                                 point: SpaceCursor.Point) async -> OrganizerDragFinishResult {
        await finishOrganizerZoneDrag(token: token, zoneId: zone.zoneId, revision: zone.revision, point: point)
    }

    func activeDrags() -> [ActiveDragState] {
        let now = SpaceCursor.now
        if dragRoomExpiry.map({ now >= $0 }) == true { return [] }
        return drags.activeLeases.compactMap { lease in
            guard now < lease.deadline else { return nil }
            let peerID: String
            if lease.binding == organizerBinding {
                peerID = organizer
            } else if let found = channels.first(where: { $0.value.nonce == lease.binding })?.key {
                peerID = found
            } else {
                return nil
            }
            return ActiveDragState(target: lease.target, peerID: peerID,
                                   token: String(lease.token), preview: lease.preview)
        }
    }

    func displayPosition(forZone zoneId: String, in document: SharedSpaceDocument) -> SpaceCursor.Point? {
        guard let zone = document.canvasZone(zoneId) else { return nil }
        let now = SpaceCursor.now
        if dragRoomExpiry.map({ now >= $0 }) != true,
           let lease = drags.activeLease(for: .zone(zoneId), at: now),
           let preview = lease.preview {
            return preview
        }
        return SpaceCursor.Point(x: zone.boardPosition.x, y: zone.boardPosition.y)
    }

    func displayPosition(forItem itemId: String, in document: SharedSpaceDocument) -> SpaceCursor.Point? {
        guard let item = document.items.first(where: { $0.itemId == itemId && !$0.deleted }),
              let world = document.worldPosition(for: item) else { return nil }
        let confirmed = SpaceCursor.Point(x: world.x, y: world.y)
        let now = SpaceCursor.now
        if dragRoomExpiry.map({ now >= $0 }) != true {
            if let lease = drags.activeLease(for: .card(itemId, parent: item.zoneId), at: now),
               let preview = lease.preview {
                return preview
            }
            if let zoneId = item.zoneId,
               let zone = document.canvasZone(zoneId),
               let zoneLease = drags.activeLease(for: .zone(zoneId), at: now),
               let previewZone = zoneLease.preview {
                return SpaceDrag.childDisplayPosition(
                    confirmedChild: confirmed,
                    confirmedZone: SpaceCursor.Point(x: zone.boardPosition.x, y: zone.boardPosition.y),
                    previewZone: previewZone
                )
            }
        }
        return confirmed
    }

    private static func zoneCommandDragSpec(_ op: SpaceOperation) -> (target: SpaceDrag.Target, version: String, point: SpaceCursor.Point)? {
        switch op.action {
        case .moveZone:
            guard op.targetItemId == nil,
                  let payload = try? JSONDecoder().decode(SharedSpaceMoveZonePayload.self, from: Data(op.payloadJson.utf8)),
                  payload.baseZoneRevision > 0,
                  op.baseItemRevision == payload.baseZoneRevision,
                  SpaceDrag.isValidIdentifier(payload.zoneId) else { return nil }
            return (.zone(payload.zoneId), String(payload.baseZoneRevision),
                    .init(x: payload.worldOrigin.x, y: payload.worldOrigin.y))
        case .moveCanvasItem:
            guard let itemID = op.targetItemId, SpaceDrag.isValidIdentifier(itemID),
                  let payload = try? JSONDecoder().decode(SharedSpaceMoveCanvasItemPayload.self, from: Data(op.payloadJson.utf8)),
                  (payload.expectedZoneId != nil) == (payload.baseZoneRevision != nil) else { return nil }
            if let zoneID = payload.expectedZoneId {
                guard SpaceDrag.isValidIdentifier(zoneID),
                      let zoneRev = payload.baseZoneRevision, zoneRev > 0 else { return nil }
                return (.card(itemID, parent: zoneID), "\(op.baseItemRevision):\(zoneRev)",
                        .init(x: payload.targetWorldOrigin.x, y: payload.targetWorldOrigin.y))
            }
            return (.card(itemID, parent: nil), String(op.baseItemRevision),
                    .init(x: payload.targetWorldOrigin.x, y: payload.targetWorldOrigin.y))
        default:
            return nil
        }
    }

    private func isBlockedByDrag(_ op: SpaceOperation, document doc: SharedSpaceDocument) -> Bool {
        let actualParent: (String) -> String? = { itemID in
            doc.items.first(where: { $0.itemId == itemID && !$0.deleted })?.zoneId
        }
        switch op.action {
        case .createZone:
            if let payload = try? JSONDecoder().decode(SharedSpaceCreateZonePayload.self, from: Data(op.payloadJson.utf8)) {
                return drags.occupied(.zone(payload.zoneId))
            }
        case .renameZone:
            if let payload = try? JSONDecoder().decode(SharedSpaceRenameZonePayload.self, from: Data(op.payloadJson.utf8)) {
                return drags.occupied(.zone(payload.zoneId))
            }
        case .moveZone:
            if let payload = try? JSONDecoder().decode(SharedSpaceMoveZonePayload.self, from: Data(op.payloadJson.utf8)) {
                return drags.occupied(.zone(payload.zoneId))
            }
        case .dissolveZone:
            if let payload = try? JSONDecoder().decode(SharedSpaceDissolveZonePayload.self, from: Data(op.payloadJson.utf8)) {
                return drags.occupied(.zone(payload.zoneId))
            }
        case .putItemInZone:
            if let itemID = op.targetItemId,
               let payload = try? JSONDecoder().decode(SharedSpacePutItemInZonePayload.self, from: Data(op.payloadJson.utf8)) {
                return drags.occupied(.card(itemID, parent: actualParent(itemID))) ||
                    drags.occupied(.zone(payload.targetZoneId))
            }
        case .transferItemZone:
            if let itemID = op.targetItemId,
               let payload = try? JSONDecoder().decode(SharedSpaceTransferItemZonePayload.self, from: Data(op.payloadJson.utf8)) {
                return drags.occupied(.card(itemID, parent: actualParent(itemID))) ||
                    drags.occupied(.zone(payload.sourceZoneId)) ||
                    drags.occupied(.zone(payload.targetZoneId))
            }
        case .extractItemFromZone:
            if let itemID = op.targetItemId,
               let payload = try? JSONDecoder().decode(SharedSpaceExtractItemFromZonePayload.self, from: Data(op.payloadJson.utf8)) {
                return drags.occupied(.card(itemID, parent: actualParent(itemID))) ||
                    drags.occupied(.zone(payload.sourceZoneId))
            }
        case .moveCanvasItem:
            if let itemID = op.targetItemId,
               let payload = try? JSONDecoder().decode(SharedSpaceMoveCanvasItemPayload.self, from: Data(op.payloadJson.utf8)) {
                return drags.occupied(.card(itemID, parent: actualParent(itemID))) ||
                    drags.occupied(.card(itemID, parent: payload.expectedZoneId))
            }
        default:
            break
        }
        if let itemID = op.targetItemId {
            return drags.occupied(.card(itemID, parent: actualParent(itemID)))
        }
        return false
    }

    private func sendZoneDenial(opId: String, on active: Channel) {
        let denial = ["type": "SPACE_ZONE_RESULT", "id": opId, "status": "denied"]
        guard let replyData = try? JSONEncoder().encode(denial),
              replyData.count <= min(512, active.transport.negotiatedMaxMessageSize) else { return }
        try? active.transport.send(replyData)
    }

    private func acceptDragMove(_ op: SpaceOperation, request: [String: Any], channel: Channel) -> Bool {
        let now = SpaceCursor.now
        expireDrags(now)
        guard let item = op.targetItemId else { return false }
        let target = SpaceDrag.Target.card(item, parent: nil)
        guard let raw = request["drag_token"] else { return !drags.occupied(target) }
        guard channel.dragSubscribed, let text = raw as? String, let token = SpaceDrag.parseCounter(text),
              let payload = try? JSONDecoder().decode(SharedSpaceMoveItemPayload.self, from: Data(op.payloadJson.utf8)),
              let point = payload.boardPosition else { return false }
        // The signed operation below performs the authoritative revision and membership checks.
        switch drags.finish(binding: channel.nonce, token: token, target: target,
                            version: String(op.baseItemRevision), point: .init(x: point.x, y: point.y), at: now) {
        case .commit(let lease, _): releaseDrag(lease); return true
        case .rollback(let lease): releaseDrag(lease); return false
        case .ignored: return false
        }
    }

    private func scheduleCursors() {
        let dragDeadline = drags.nextDeadline.map { min($0, dragRoomExpiry ?? .max) }
        let next = [cursorRelay.nextDeadline, cursorReceiver.nextDeadline, dragDeadline].compactMap { $0 }.min()
        guard let next, cursorDeadline.map({ $0 > next }) ?? true else { return }
        cursorWake?.cancel()
        cursorDeadline = next
        cursorWake = Task { [weak self] in
            let now = SpaceCursor.now
            if next > now { try? await Task.sleep(for: .milliseconds(Int64(next - now))) }
            guard !Task.isCancelled else { return }
            await self?.flushCursors()
        }
    }

    private func flushCursors() {
        cursorDeadline = nil
        cursorWake = nil
        let now = SpaceCursor.now
        expireDrags(now)
        for delivery in cursorRelay.flush(at: now) { deliverCursor(delivery) }
        for id in cursorReceiver.expire(at: now) { cursorHandler?(id, nil) }
        scheduleCursors()
    }

    private func detachCursor(_ id: String, nonce: String) {
        guard let ch = channels[id], ch.nonce == nonce else { return }
        channels[id]?.dragSubscribed = false
        channels[id]?.zoneDragSubscribed = false
        if let lease = drags.cancel(binding: nonce) { releaseDrag(lease) }
        ch.cursorTask?.cancel()
        channels[id]?.cursorTask = nil
        channels[id]?.cursorBinding = nil
        if let binding = ch.cursorBinding, let hide = cursorRelay.revoke(binding) { deliverCursor(hide) }
    }

    private func closeChannel(_ id: String) {
        if let nonce = channels[id]?.nonce { detachCursor(id, nonce: nonce) }
        guard let removed = channels.removeValue(forKey: id) else { return }
        endTransfers(reason: "disconnected") { $0.requesterDeviceId == id || $0.ownerDeviceId == id }
        if let checkSessionId = removed.fileStatusCheckSessionId {
            _ = fileAvailabilityTracker.markOwnerDisconnected(ownerDeviceId: id, connectionId: checkSessionId)
            broadcastFileStatusChanges(forOwner: id)
        }
        removed.transport.close()
    }

    private func startChannel(_ id: String, nonce: String) {
        guard nonce != organizerBinding, !nonce.hasPrefix("local-organizer-") else { return }
        closeChannel(id)
        guard P2PDefaultTransport.isWebRTCLinked else { return }
        do {
            let transport = try P2PDefaultTransport.makeSpaceTransport(iceServers: iceServers)
            channels[id] = Channel(nonce: nonce, transport: transport)
            try transport.startOffer(channelLabel: P2PDefaultTransport.spaceLabel)
            Task { [weak self] in
                for await event in transport.events {
                    guard let self, await self.handleEvent(event, id: id, nonce: nonce) else { break }
                }
            }
        } catch { closeChannel(id) }
    }

    private func handleSignal(_ msg: [String: Any], from id: String, channel: Channel) throws {
        switch msg["type"] as? String {
        case "SPACE_ANSWER":
            guard !channel.verified, let sdp = msg["sdp"] as? String,
                  let encoded = msg["signature"] as? String else { throw Failure.invalidMessage }
            let doc = try access.authorizedDocument(spaceId: invite.spaceId, requesterDeviceId: id,
                                                      nowMs: Int64(Date().timeIntervalSince1970 * 1000))
            guard let key = doc.members.first(where: { $0.deviceId == id })?.publicKeyB64 else {
                throw Failure.invalidMessage
            }
            let publicKey = try P256.Signing.PublicKey(x963Representation: P2PCrypto.base64UrlDecode(key))
            let signature = try P256.Signing.ECDSASignature(rawRepresentation: P2PCrypto.base64UrlDecode(encoded))
            let message = "dd-space-answer-v1:\(invite.spaceId):\(channel.nonce):\(id):\(sdp)"
            guard publicKey.isValidSignature(signature, for: Data(message.utf8)) else { throw Failure.invalidMessage }
            try channel.transport.setRemoteDescription(sdp: sdp, type: "answer")
            channels[id]?.verified = true
            channels[id]?.verifiedKey = key
            for (candidate, mid) in channel.candidates {
                try channel.transport.addRemoteCandidate(candidate: candidate, sdpMid: mid)
            }
            channels[id]?.candidates.removeAll()
        case "SPACE_ICE_CANDIDATE":
            guard let candidate = msg["candidate"] as? String, !candidate.isEmpty,
                  !candidate.lowercased().contains(" typ relay") else { return }
            let mid = msg["sdpMid"] as? String
            if channel.verified {
                try channel.transport.addRemoteCandidate(candidate: candidate, sdpMid: mid)
            } else if channel.candidates.count < 64 {
                channels[id]?.candidates.append((candidate, mid))
            }
        case "SPACE_BYE": closeChannel(id)
        default: break
        }
    }

    private func handleEvent(_ event: P2PTransportEvent, id: String, nonce: String) async -> Bool {
        guard let channel = channels[id], channel.nonce == nonce else { return false }
        do {
            switch event {
            case .localDescription(let sdp, let type) where type == "offer":
                try await send(["type": "SPACE_OFFER", "toPeerId": id, "sdp": sdp])
            case .localCandidate(let candidate, let mid):
                try await send(["type": "SPACE_ICE_CANDIDATE", "toPeerId": id,
                                "candidate": candidate, "sdpMid": mid ?? "0"])
            case .bufferedAmountLow:
                pumpFileStatusSubscriber(id: id, nonce: nonce)
            case .dataChannelMessage(let data):
                guard channel.verified, data.count <= SpaceFileStatus.Limits.maxFrameBytes,
                      let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = request["type"] as? String else { throw Failure.invalidMessage }
                if SpaceDirectSignal.handles(type) {
                    if channel.directSubscribed, let signal = try? SpaceDirectSignal.decode(data) {
                        await routeDirect(signal, from: id)
                    }
                    return channels[id]?.nonce == nonce
                }
                if SpaceTransferControl.handles(type) {
                    try handleTransfer(try SpaceTransferControl.decode(data), from: id, channel: channel)
                    return channels[id]?.nonce == nonce
                }
                if SpaceFileStatus.isFileStatusMessageType(type) {
                    handleFileStatusMessage(type: type, data: data, object: request, id: id, channel: channel)
                    return true
                }
                guard data.count <= 4096 else { throw Failure.invalidMessage }
                if type.hasPrefix("SPACE_DRAG_") {
                    try handleDrag(type, request, id: id, channel: channel)
                    return true
                }
                if type == "SPACE_MOVE" {
                    guard let encoded = request["operation"] as? String else { throw Failure.invalidMessage }
                    let op = try JSONDecoder().decode(SpaceOperation.self, from: Data(encoded.utf8))
                    let allowed = acceptDragMove(op, request: request, channel: channel)
                    let result = allowed ? (try? access.applyGuestMove(spaceId: invite.spaceId, deviceId: id,
                        operation: op, nowMs: Int64(Date().timeIntervalSince1970 * 1000))) ?? "denied" : "denied"
                    let response = ["type": "SPACE_MOVE_RESULT", "id": op.opId, "status": result]
                    try channel.transport.send(JSONEncoder().encode(response))
                    if result == "applied" { await notify?() }
                    return true
                }
                if type == "SPACE_ZONE_COMMAND" {
                    guard channel.catalogVersion == 2,
                          let verifiedKey = channel.verifiedKey,
                          let encoded = request["operation"] as? String,
                          encoded.utf8.count <= 4096 else { throw Failure.invalidMessage }
                    let op = try JSONDecoder().decode(SpaceOperation.self, from: Data(encoded.utf8))
                    guard !op.opId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw Failure.invalidMessage
                    }
                    try SharedSpaceValidator.validateIdentifier(op.opId, field: "op_id")
                    let now = SpaceCursor.now
                    expireDrags(now)
                    guard let active = channels[id], active.nonce == nonce else { return false }
                    if let rawToken = request["drag_token"] {
                        guard active.zoneDragSubscribed,
                              let text = rawToken as? String,
                              let token = SpaceDrag.parseCounter(text) else {
                            sendZoneDenial(opId: op.opId, on: active)
                            return true
                        }
                        guard op.accessGeneration == active.sentGeneration,
                              let spec = Self.zoneCommandDragSpec(op) else {
                            if let lease = drags.lease(for: active.nonce), lease.token == token,
                               let released = drags.cancel(binding: active.nonce) {
                                releaseDrag(released)
                                scheduleCursors()
                            }
                            if let current = channels[id], current.nonce == nonce {
                                sendZoneDenial(opId: op.opId, on: current)
                            }
                            return channels[id]?.nonce == nonce
                        }
                        switch drags.finish(binding: active.nonce, token: token, target: spec.target,
                                            version: spec.version, point: spec.point, at: now) {
                        case .commit(let lease, _):
                            releaseDrag(lease)
                            scheduleCursors()
                            guard channels[id]?.nonce == nonce else { return false }
                        case .rollback(let lease):
                            releaseDrag(lease)
                            scheduleCursors()
                            if let current = channels[id], current.nonce == nonce {
                                sendZoneDenial(opId: op.opId, on: current)
                            }
                            return channels[id]?.nonce == nonce
                        case .ignored:
                            sendZoneDenial(opId: op.opId, on: active)
                            return true
                        }
                    } else if !drags.isEmpty {
                        let doc = try access.authorizedDocument(
                            spaceId: invite.spaceId,
                            requesterDeviceId: id,
                            nowMs: Int64(Date().timeIntervalSince1970 * 1000)
                        )
                        if doc.space.accessGeneration != cursorGeneration {
                            updateCursorGeneration(doc.space.accessGeneration)
                            return channels[id]?.nonce == nonce
                        }
                        if isBlockedByDrag(op, document: doc) {
                            if let current = channels[id], current.nonce == nonce {
                                sendZoneDenial(opId: op.opId, on: current)
                            }
                            return channels[id]?.nonce == nonce
                        }
                    }
                    let outcome = try access.applyGuestZoneCommand(
                        spaceId: invite.spaceId,
                        organizerDeviceId: organizer,
                        deviceId: id,
                        publicKeyB64: verifiedKey,
                        operation: op,
                        nowMs: Int64(Date().timeIntervalSince1970 * 1000)
                    )
                    var response: [String: String] = ["type": "SPACE_ZONE_RESULT", "id": op.opId]
                    var appliedRevision: UInt64?
                    switch outcome {
                    case .applied(let rev):
                        response["status"] = "applied"
                        response["revision"] = String(rev)
                        appliedRevision = rev
                    case .duplicate(let rev):
                        response["status"] = "duplicate"
                        response["revision"] = String(rev)
                    case .conflict(let rev):
                        response["status"] = "conflict"
                        response["revision"] = String(rev)
                    case .denied:
                        response["status"] = "denied"
                    }
                    // The guest starts a 50 ms recovery timer at ACK. Read the
                    // sender's authorized snapshot first, then send ACK and its
                    // change consecutively, before loading any other reader.
                    let senderDocument = appliedRevision.flatMap { _ in
                        try? access.authorizedDocument(spaceId: invite.spaceId, requesterDeviceId: id,
                                                       nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                    }
                    if let active = channels[id], active.nonce == nonce {
                        do {
                            let replyData = try JSONEncoder().encode(response)
                            guard replyData.count <= min(512, active.transport.negotiatedMaxMessageSize) else {
                                throw Failure.invalidMessage
                            }
                            try active.transport.send(replyData)
                        } catch {
                            // The write already committed. Only the sender loses its channel.
                            if channels[id]?.nonce == nonce { closeChannel(id) }
                        }
                    }
                    if let rev = appliedRevision {
                        publishChanges(rev, sender: id, senderDocument: senderDocument)
                        await notify?()
                    }
                    return channels[id]?.nonce == nonce
                }
                guard type == "SPACE_SYNC_REQUEST" else { throw Failure.invalidMessage }
                let doc = try access.authorizedDocument(spaceId: invite.spaceId, requesterDeviceId: id,
                                                         nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                guard doc.members.contains(where: { $0.deviceId == id && $0.publicKeyB64 == channel.verifiedKey }) else {
                    throw Failure.invalidMessage
                }
                if cachedFileIndex == nil || fileIndexDirty
                    || cachedIndexRevision != doc.space.catalogRevision
                    || cachedIndexGeneration != doc.space.accessGeneration {
                    syncFileStatusIndex(doc, forceGenerationReset: false)
                }
                let sync = try JSONDecoder().decode(CatalogRequest.self, from: data)
                let version = sync.catalog_version ?? 1
                guard (version == 1 || version == 2),
                      channel.catalogVersion == nil || channel.catalogVersion == version else { throw Failure.invalidMessage }
                var offset = 0
                if let cursor = sync.offset {
                    guard cursor == channel.nextOffset, sync.revision == channel.sentRevision.map(String.init),
                          version == 1 || sync.access_generation == channel.sentGeneration.map(String.init) else {
                        throw Failure.invalidMessage
                    }
                    if channel.sentRevision == doc.space.catalogRevision,
                       channel.sentGeneration == doc.space.accessGeneration { offset = cursor }
                }
                if sync.offset == nil {
                    channels[id]?.sentRevision = nil
                    channels[id]?.sentSequence = nil
                    channels[id]?.sentGeneration = nil
                    channels[id]?.nextOffset = nil
                }
                let page = try Self.catalogPage(doc, offset: offset, includeZones: version == 2,
                                                maxBytes: channel.transport.negotiatedMaxMessageSize)
                updateCursorGeneration(doc.space.accessGeneration)
                channels[id]?.catalogVersion = version
                channels[id]?.nextOffset = page.next
                channels[id]?.sentGeneration = doc.space.accessGeneration
                channels[id]?.sentRevision = doc.space.catalogRevision
                channels[id]?.sentSequence = doc.opLog.last?.sequence ?? doc.compactedThroughSequence ?? 0
                let prevNotified = channels[id]?.notifiedRevision ?? 0
                channels[id]?.notifiedRevision = max(prevNotified, doc.space.catalogRevision)
                if page.next == nil && version == 2 { enableCursors(id, document: doc) }
                try channel.transport.send(page.data)
            case .dataChannelClosed, .error: throw Failure.invalidMessage
            default: break
            }
            return true
        } catch {
            if channels[id]?.nonce == nonce { closeChannel(id) }
            return false
        }
    }

    /// Build a compact `SPACE_CATALOG_CHANGED` `zone_delta` v1 frame strictly from the confirmed
    /// persisted document and last committed `move_zone` opLog entry. Returns `nil` when any
    /// precondition fails or the serialized frame exceeds `min(maxBytes, 65_536)`.
    static func zoneMoveDelta(
        document doc: SharedSpaceDocument,
        baseRevision: UInt64,
        baseSequence: UInt64,
        maxBytes: Int
    ) -> Data? {
        guard baseRevision < UInt64.max,
              doc.space.catalogRevision == baseRevision + 1,
              baseSequence < UInt64.max,
              let op = doc.opLog.last,
              let sequence = op.sequence,
              sequence == baseSequence + 1,
              op.action == .moveZone,
              op.targetItemId == nil,
              let payload = try? JSONDecoder().decode(SharedSpaceMoveZonePayload.self, from: Data(op.payloadJson.utf8)),
              let zone = doc.canvas?.zones.first(where: { $0.zoneId == payload.zoneId }),
              payload.baseZoneRevision > 0,
              payload.baseZoneRevision < UInt64.max,
              zone.revision == payload.baseZoneRevision + 1,
              zone.boardPosition.isValidCanvasFrame else {
            return nil
        }
        var childUpdates: [[String: Any]] = []
        for item in doc.items where !item.deleted && item.zoneId == payload.zoneId {
            guard let pos = doc.worldPosition(for: item), pos.isValidCanvasFrame else {
                return nil
            }
            childUpdates.append([
                "item_id": item.itemId,
                "board_x": pos.x,
                "board_y": pos.y,
            ])
        }
        let frame: [String: Any] = [
            "type": "SPACE_CATALOG_CHANGED",
            "base": String(baseRevision),
            "revision": String(doc.space.catalogRevision),
            "zone_delta": [
                "version": 1,
                "kind": "move_zone",
                "access_generation": String(doc.space.accessGeneration),
                "zone_id": zone.zoneId,
                "base_zone_revision": String(payload.baseZoneRevision),
                "zone_revision": String(zone.revision),
                "board_x": zone.boardPosition.x,
                "board_y": zone.boardPosition.y,
                "items": childUpdates,
            ] as [String: Any],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: frame),
              data.count <= min(65_536, maxBytes) else {
            return nil
        }
        return data
    }

    /// Serialize the whole layout with drag admission. Peers refresh through
    /// the normal catalog notification, without a new wire operation.
    func arrangeCanvas(expectedRevision: UInt64, nowMs: Int64) throws -> SharedSpaceCanvasArrangePlan {
        guard !stopped, let identity = organizerIdentity, identity.deviceId == organizer else {
            throw Failure.invalidMessage
        }
        expireDrags(SpaceCursor.now)
        guard drags.isEmpty else { throw SpaceCanvasError.invalidCanvas("active drag") }
        let plan = try access.arrangeCanvas(spaceId: invite.spaceId, identity: identity,
                                            expectedRevision: expectedRevision, nowMs: nowMs)
        catalogChanged(expectedRevision + 1)
        return plan
    }

    // No catalog metadata is sent until a verified guest has requested its first page.
    func catalogChanged(_ revision: UInt64) {
        fileIndexDirty = true
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if let doc = try? loadOrganizerDocumentForFileStatus(nowMs: nowMs) {
            if channels.isEmpty && !drags.isEmpty {
                updateCursorGeneration(doc.space.accessGeneration)
            }
            syncFileStatusIndex(doc, forceGenerationReset: false)
        } else if channels.isEmpty && !drags.isEmpty {
            for lease in drags.clear() { releaseDrag(lease) }
            organizerLastPreview = nil
            organizerDragGeneration = nil
            scheduleCursors()
        }
        publishChanges(revision, sender: nil, senderDocument: nil)
    }

    private func publishChanges(_ revision: UInt64, sender: String?, senderDocument: SharedSpaceDocument?) {
        if sender != nil || senderDocument != nil {
            fileIndexDirty = true
            if let senderDocument {
                syncFileStatusIndex(senderDocument, forceGenerationReset: false)
            } else if let doc = try? loadOrganizerDocumentForFileStatus(nowMs: Int64(Date().timeIntervalSince1970 * 1000)) {
                syncFileStatusIndex(doc, forceGenerationReset: false)
            }
        }
        var ids = Array(channels.keys)
        if let sender, let index = ids.firstIndex(of: sender) { ids.swapAt(0, index) }
        for id in ids {
            guard let channel = channels[id], channel.verified, let sent = channel.sentRevision,
                  max(sent, channel.notifiedRevision ?? 0) < revision else { continue }
            do {
                let doc = try (id == sender ? senderDocument : nil) ?? access.authorizedDocument(
                    spaceId: invite.spaceId, requesterDeviceId: id, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                guard doc.members.contains(where: { $0.deviceId == id && $0.publicKeyB64 == channel.verifiedKey }) else {
                    throw Failure.invalidMessage
                }
                updateCursorGeneration(doc.space.accessGeneration)
                let maxFrameBytes = min(65_536, channel.transport.negotiatedMaxMessageSize,
                                        SharedSpaceLimits.current.maxMessageBytes)
                if channel.nextOffset == nil, channel.catalogVersion == 2,
                   channel.sentGeneration == doc.space.accessGeneration,
                   let baseSequence = channel.sentSequence,
                   let delta = Self.zoneMoveDelta(document: doc, baseRevision: sent,
                                                  baseSequence: baseSequence, maxBytes: maxFrameBytes) {
                    try channel.transport.send(delta)
                    channels[id]?.sentRevision = doc.space.catalogRevision
                    channels[id]?.sentSequence = doc.opLog.last?.sequence
                    channels[id]?.notifiedRevision = doc.space.catalogRevision
                    continue
                }
                if channel.nextOffset == nil, channel.sentGeneration == doc.space.accessGeneration,
                   doc.space.catalogRevision == sent + 1,
                   let op = doc.opLog.last, let sequence = op.sequence, sequence > 0,
                   channel.sentSequence == sequence - 1,
                   op.action == .updateNote || op.action == .moveItem || op.action == .moveCanvasItem,
                   let item = doc.items.first(where: { $0.itemId == op.targetItemId && !$0.deleted && $0.zoneId == nil }) {
                    let owner = doc.members.first { $0.deviceId == item.authorDeviceId }?.displayName
                    let frame: [String: Any] = ["type": "SPACE_CATALOG_CHANGED", "base": String(sent),
                        "revision": String(doc.space.catalogRevision), "replacement": Self.catalogRow(item, in: doc, owner: owner)]
                    let payload = try JSONSerialization.data(withJSONObject: frame)
                    if payload.count <= maxFrameBytes {
                        try channel.transport.send(payload)
                        channels[id]?.sentRevision = doc.space.catalogRevision
                        channels[id]?.sentSequence = sequence
                        channels[id]?.notifiedRevision = doc.space.catalogRevision
                        continue
                    }
                }
                let message = ["type": "SPACE_CATALOG_CHANGED", "revision": String(doc.space.catalogRevision)]
                try channel.transport.send(JSONEncoder().encode(message))
                channels[id]?.notifiedRevision = doc.space.catalogRevision
            } catch { closeChannel(id) }
        }
    }

    private static func catalogRow(_ item: SpaceItem, in doc: SharedSpaceDocument, owner: String?) -> [String: Any] {
        var row: [String: Any] = ["item_id": item.itemId, "kind": item.kind.rawValue,
                                  "author_device_id": item.authorDeviceId, "title": item.title]
        row["item_revision"] = String(item.revision)
        row["access_generation"] = String(doc.space.accessGeneration)
        row["zone_id"] = item.zoneId
        row["owner_display_name"] = owner
        row["note_text"] = item.noteText
        row["link_url"] = item.linkURL
        row["file_size_bytes"] = item.file?.sizeBytes
        // The original transfer channel is not negotiated by this catalog service.
        if item.file != nil { row["availability"] = "offline" }
        if let position = doc.worldPosition(for: item) {
            row["board_x"] = position.x
            row["board_y"] = position.y
            row["board_width"] = position.width
            row["board_height"] = position.height
            row["board_z_index"] = position.zIndex
        }
        return row
    }

    private struct CatalogRequest: Decodable {
        let catalog_version: Int?
        let offset: Int?
        let revision: String?
        let access_generation: String?
    }

    /// V2 cursors enumerate zones first, then all item slots (including tombstones).
    /// Only public fields are projected. In particular, positions are already world coordinates.
    static func catalogPage(_ doc: SharedSpaceDocument, offset: Int, includeZones: Bool,
                            maxBytes: Int) throws -> (data: Data, next: Int?) {
        let limits = SharedSpaceLimits.current
        let zones = includeZones ? doc.canvas?.zones ?? [] : []
        guard zones.count <= limits.maxItemsPerSpace, doc.items.count <= limits.maxItemsPerSpace else {
            throw Failure.invalidMessage
        }
        let count = zones.count + doc.items.count
        guard (0...count).contains(offset) else { throw Failure.invalidMessage }
        let limit = min(65_536, maxBytes, limits.maxMessageBytes)
        let names = Dictionary(doc.members.map { ($0.deviceId, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        let space = ["title": doc.space.title, "preferred_view": doc.space.preferredView.rawValue]
        var frame: [String: Any] = ["type": "SPACE_CATALOG_SNAPSHOT", "space": space, "items": [],
                                   "revision": String(doc.space.catalogRevision), "offset": offset]
        if includeZones {
            frame["catalog_version"] = 2
            frame["zone_commands_version"] = 1
            frame["cursor_version"] = 1
            frame["drag_version"] = 1
            frame["zone_drag_version"] = 1
            frame["file_status_version"] = 1
            frame["transfer_control_version"] = 1
            frame["direct_link_version"] = 1
            frame["space_id"] = doc.space.spaceId
            frame["access_generation"] = String(doc.space.accessGeneration)
            frame["zones"] = []
        }
        var cursor = offset
        var items: [[String: Any]] = []
        var zoneRows: [[String: Any]] = []
        var used = try JSONSerialization.data(withJSONObject: frame).count
        while cursor < count && items.count + zoneRows.count < limits.snapshotPageSize {
            let row: [String: Any]
            let isZone = cursor < zones.count
            if isZone {
                let zone = zones[cursor]
                let pos = zone.boardPosition
                row = ["zone_id": zone.zoneId, "title": zone.title, "revision": String(zone.revision),
                       "board_x": pos.x, "board_y": pos.y, "board_width": pos.width,
                       "board_height": pos.height, "board_z_index": pos.zIndex]
            } else {
                let item = doc.items[cursor - zones.count]
                guard item.spaceId == doc.space.spaceId else { throw Failure.invalidMessage }
                if item.deleted { cursor += 1; continue }
                row = catalogRow(item, in: doc, owner: names[item.authorDeviceId])
            }
            let comma = (isZone ? zoneRows.isEmpty : items.isEmpty) ? 0 : 1
            let size = try JSONSerialization.data(withJSONObject: row).count + comma
            // Reserve the complete cursor field, including its comma, unless this is the final row.
            let overhead = cursor + 1 == count ? 0 : #","next":"#.utf8.count + String(count).utf8.count
            if used + size + overhead > limit {
                guard !items.isEmpty || !zoneRows.isEmpty else { throw Failure.invalidMessage }
                break
            }
            if isZone { zoneRows.append(row) } else { items.append(row) }
            used += size
            cursor += 1
        }
        frame["items"] = items
        if includeZones { frame["zones"] = zoneRows }
        let next = cursor < count ? cursor : nil
        frame["next"] = next
        let payload = try JSONSerialization.data(withJSONObject: frame)
        guard payload.count <= limit else { throw Failure.invalidMessage }
        return (payload, next)
    }

    func stop() {
        stopped = true
        endTransfers(reason: "disconnected") { _ in true }
        transferHandler = nil
        directReadyHandler = nil
        organizerVerifyTask?.cancel()
        organizerVerifyTask = nil
        fileAvailabilityTracker.setOrganizerOnline(false)
        if let orgSession = organizerCheckSessionId {
            _ = fileAvailabilityTracker.markOwnerDisconnected(ownerDeviceId: organizer, connectionId: orgSession)
            organizerCheckSessionId = nil
        }
        organizerVerifyGeneration = nil
        organizerItemCheckEpoch.removeAll()
        organizerItemCheckSeq.removeAll()
        lastPublicFileStatuses.removeAll()
        let fsHandler = fileStatusHandler
        fileStatusHandler = nil
        fsHandler?(.cleared(reason: .organizerOffline))
        Self.recordTokenFloor(drags.lastIssuedToken, for: invite.spaceId)
        for lease in drags.clear() { releaseDrag(lease) }
        organizerLastPreview = nil
        organizerDragGeneration = nil
        for id in Array(channels.keys) { closeChannel(id) }
        cursorWake?.cancel()
        cursorWake = nil
        cursorDeadline = nil
        cursorOwner = nil
        cursorRelay.clear()
        for id in cursorReceiver.expire(at: UInt64.max) { cursorHandler?(id, nil) }
        cursorReceiver = SpaceCursor.Receiver()
        cursorHandler = nil
        dragHandler = nil
        socket.cancel(with: .goingAway, reason: nil)
        notify = nil
        pendingRequests.removeAll()
        for (id, nonce) in guests { disconnect(id, nonce: nonce) }
    }

    // MARK: - Live File Availability Status (S4.2a)

    func setFileStatusHandler(_ handler: (@Sendable (SpaceFileStatusEvent) -> Void)?) {
        fileStatusHandler = handler
    }

    func setOrganizerFileSource(_ source: any SpaceLocalFileSource) {
        organizerFileSource = source
    }

    func setOrganizerBindingsProvider(_ provider: (@Sendable (String) throws -> [SpaceLocalFileBinding])?) {
        organizerBindingsProvider = provider
    }

    func fileStatusMetrics() -> SpaceFileStatusHostMetrics {
        fileStatusMetricsState
    }

    func fileStatus(for itemId: String) -> SpaceLiveFileStatus? {
        guard !stopped, fileAvailabilityTracker.isOrganizerOnline else { return nil }
        return lastPublicFileStatuses[itemId]?.toLiveStatus()
    }

    func allFileStatuses() -> [String: SpaceLiveFileStatus] {
        guard !stopped, fileAvailabilityTracker.isOrganizerOnline else { return [:] }
        var out: [String: SpaceLiveFileStatus] = [:]
        out.reserveCapacity(lastPublicFileStatuses.count)
        for (itemId, entry) in lastPublicFileStatuses {
            out[itemId] = entry.toLiveStatus()
        }
        return out
    }

    /// Read-only download readiness evaluation for future S4.3 integration.
    /// Fails closed if the host session is stopped or organizer is offline even if `organizerOnline == true`.
    func prepareFileDownload(
        itemId: String,
        requesterDeviceId: String,
        organizerOnline: Bool? = nil,
        expectedBindingId: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> SpaceFileAvailabilityResolution {
        guard !stopped, fileAvailabilityTracker.isOrganizerOnline, organizerOnline != false,
              let index = ensureFileStatusIndex(nowMs: nowMs) else {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .organizerOffline,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .organizerOffline,
                canRequestDownload: false
            )
        }
        return fileAvailabilityTracker.evaluate(
            itemId: itemId,
            in: index,
            requesterDeviceId: requesterDeviceId,
            organizerOnline: fileAvailabilityTracker.isOrganizerOnline && organizerOnline != false,
            expectedBindingId: expectedBindingId,
            nowMs: nowMs
        )
    }

    /// Preserved S4.3 hook for issuing a verified transfer grant via `SharedSpaceTransferEngine`.
    /// Not exposed over the wire in S4.2a.
    func issueVerifiedTransferGrant(
        itemId: String,
        requesterDeviceId: String,
        organizerOnline: Bool? = nil,
        expectedPeerKeys: [String: String] = [:],
        expectedBindingId: String? = nil,
        transferId: String = "xfer-\(UUID().uuidString.lowercased())",
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SpaceTransferGrant {
        guard !stopped, fileAvailabilityTracker.isOrganizerOnline, organizerOnline != false else {
            throw SharedSpaceTransferError.itemUnavailable(.organizerOffline)
        }
        guard let identity = organizerIdentity, identity.deviceId == organizer else {
            throw SharedSpaceTransferError.unauthorized("not_organizer")
        }
        let engine = SharedSpaceTransferEngine(store: access.spaceStore)
        return try engine.issueVerifiedTransferGrant(
            spaceId: invite.spaceId,
            itemId: itemId,
            requesterDeviceId: requesterDeviceId,
            availabilityTracker: fileAvailabilityTracker,
            organizerOnline: fileAvailabilityTracker.isOrganizerOnline && organizerOnline != false,
            expectedPeerKeys: expectedPeerKeys,
            leaseDeadline: shortLeaseDeadline(nowMs),
            expectedBindingId: expectedBindingId,
            transferId: transferId,
            organizerIdentity: identity,
            nowMs: nowMs
        )
    }

    // Admission is scoped to the two authenticated channels. Closing either channel
    // retires the grant before a replacement with the same device ID can attach.
    private struct Transfer {
        let grant: SpaceTransferGrant
        let ownerKey: String
        let requesterKey: String
        var renewal: Task<Void, Never>?
        var direct = false
        var offered = false
        var answered = false
        var candidates = 0
        var link: SpaceDirectLink?
        var ready = false
        let expiry: Task<Void, Never>
    }
    private var downloads: [String: SpaceFileDownload] = [:]
    private var transfers: [String: Transfer] = [:]
    private var transferHandler: (@Sendable (SpaceTransferControl) -> Void)?

    func setTransferHandler(_ handler: (@Sendable (SpaceTransferControl) -> Void)?) {
        transferHandler = handler
    }

    func activeTransferGrants() -> [SpaceTransferGrant] {
        transfers.values.map(\.grant)
    }

    nonisolated let downloadSpaceId: String

    func downloadFile(itemId: String, destination: URL, expectedContentVersion: String? = nil,
                      onProgress: @escaping @Sendable (SpaceFileDownloadEvent) -> Void) -> String? {
        guard let file = cachedFileIndex?.itemsById[itemId]?.file,
              channels[file.sourceDeviceId]?.directSubscribed == true else { return nil }
        let total = file.sizeBytes
        let sha = file.sha256Hex
        guard let status = fileStatus(for: itemId), status.isOriginalVerified,
              expectedContentVersion == nil || expectedContentVersion == status.contentVersion,
              let id = requestTransfer(itemId: itemId) else { return nil }
        if downloads[id] != nil { return id }
        guard let sink = try? SpaceFileDownload(destination: destination, spaceId: invite.spaceId,
            itemId: itemId, version: status.contentVersion, total: total, expectedSHA: sha, report: onProgress)
        else {
            endTransfer(id, reason: "cancelled")
            return nil
        }
        downloads[id] = sink
        if let slot = transfers[id], slot.ready, let link = slot.link {
            let offset = sink.firstPull()
            Task { await link.pull(offset) }
        }
        return id
    }

    func pauseDownload(transferId id: String) {
        guard downloads[id] != nil else { return }
        endTransfer(id, reason: "cancelled")
    }

    func requestTransfer(itemId: String) -> String? {
        if let existing = transfers.values.first(where: {
            $0.grant.requesterDeviceId == organizer && $0.grant.itemId == itemId
        }) { return existing.grant.transferId }
        guard let status = fileStatus(for: itemId), status.isOriginalVerified else { return nil }
        let id = "xfer-\(UUID().uuidString.lowercased())"
        return startTransfer(id, requester: organizer, itemId: itemId, version: status.contentVersion) ? id : nil
    }

    func cancelTransfer(transferId: String) {
        downloads.removeValue(forKey: transferId)?.stop(discard: true)
        endTransfer(transferId, reason: "cancelled")
    }

    private func handleTransfer(_ message: SpaceTransferControl, from id: String, channel: Channel) throws {
        guard !stopped, channel.catalogVersion == 2, channel.fileStatusSubscribed,
              channel.fileStatusGeneration == cachedIndexGeneration else { return }
        switch message {
        case .subscribe:
            guard channel.nextOffset == nil, channel.sentGeneration == cachedIndexGeneration else { return }
            channels[id]?.transferSubscribed = true
        case let .request(transferId, itemId, version):
            guard channel.transferSubscribed else { return }
            if let active = transfers[transferId],
               active.grant.requesterDeviceId == id || active.grant.ownerDeviceId == id { return }
            if !startTransfer(transferId, requester: id, itemId: itemId, version: version) {
                if !deliverTransfer(.ended(transferId: transferId, reason: "denied"), to: id) {
                    closeChannel(id)
                }
            }
        case .cancel(let transferId):
            guard let grant = transfers[transferId]?.grant,
                  id == grant.requesterDeviceId || id == grant.ownerDeviceId else { return }
            endTransfer(transferId, reason: "cancelled")
        case let .renew(transferId, grantId):
            renewTransfer(transferId, grantId: grantId, requester: id)
        case .subscribeDirect:
            if channel.transferSubscribed { channels[id]?.directSubscribed = true }
        case .connect, .grant, .ended:
            throw Failure.invalidMessage
        }
    }

    private func transferKey(_ id: String, in index: SpaceFileCatalogIndex) -> String? {
        guard let member = index.membersById[id], member.status == .approved,
              member.accessGeneration == index.space.accessGeneration else { return nil }
        if id == organizer {
            return organizerIdentity?.publicKeyB64 == member.publicKeyB64 ? member.publicKeyB64 : nil
        }
        guard let channel = channels[id], channel.verified, channel.transferSubscribed,
              channel.fileStatusSubscribed, channel.fileStatusGeneration == index.space.accessGeneration,
              channel.verifiedKey == member.publicKeyB64 else { return nil }
        return member.publicKeyB64
    }

    #if DEBUG
    func interruptDirectForTesting(_ id: String) async {
        await transfers[id]?.link?.interruptTransportForTesting()
    }
    private var shortLease = false
    func shortenNextLeaseForTesting() { shortLease = true }
    #endif

    private func shortLeaseDeadline(_ now: Int64) -> Int64? {
        #if DEBUG
        if shortLease {
            shortLease = false
            return now + 4000
        }
        #endif
        return nil
    }

    private func renewTransfer(_ id: String, grantId: String, requester: String) {
        guard let old = transfers[id], old.direct, old.grant.grantId == grantId,
              old.grant.requesterDeviceId == requester, let index = cachedFileIndex else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard now >= old.grant.renewalTime - 250 else { return }
        revalidateTransfers(in: index, nowMs: now)
        guard transfers[id] != nil, old.grant.expiresAtMs < (index.space.expiresAtMs ?? .max) else { return }
        transfers[id] = nil
        old.expiry.cancel()
        old.renewal?.cancel()
        if !startTransfer(id, requester: requester, itemId: old.grant.itemId, version: old.grant.contentVersion) {
            downloads.removeValue(forKey: id)?.stop(discard: false)
            for peer in [old.grant.ownerDeviceId, requester] {
                _ = deliverTransfer(.ended(transferId: id, reason: "unavailable"), to: peer)
            }
        }
        if let link = old.link { Task { await link.close() } }
    }

    private func startTransfer(_ id: String, requester: String, itemId: String, version: String) -> Bool {
        let limits = SharedSpaceLimits.current
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard !stopped, transfers[id] == nil, transfers.count < limits.maxConcurrentTransfersTotal,
              let index = cachedFileIndex, let file = index.itemsById[itemId]?.file,
              file.contentVersion == version, file.sourceDeviceId != requester,
              let requesterKey = transferKey(requester, in: index),
              let ownerKey = transferKey(file.sourceDeviceId, in: index),
              !transfers.values.contains(where: {
                  $0.grant.requesterDeviceId == requester && $0.grant.itemId == itemId
              }) else { return false }
        for peer in [requester, file.sourceDeviceId] {
            let count = transfers.values.filter {
                $0.grant.requesterDeviceId == peer || $0.grant.ownerDeviceId == peer
            }.count
            guard count < limits.maxConcurrentTransfersPerPeer else { return false }
        }
        guard let grant = try? issueVerifiedTransferGrant(
            itemId: itemId, requesterDeviceId: requester,
            expectedPeerKeys: [requester: requesterKey, file.sourceDeviceId: ownerKey],
            transferId: id, nowMs: now
        ),
              grant.ownerDeviceId == file.sourceDeviceId, grant.contentVersion == version,
              grant.accessGeneration == index.space.accessGeneration else { return false }
        let remaining = grant.expiresAtMs - Int64(Date().timeIntervalSince1970 * 1000)
        guard remaining > 0 else { return false }
        let expiry = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(remaining)) } catch { return }
            await self?.expireTransfer(grant)
        }
        transfers[id] = Transfer(grant: grant, ownerKey: ownerKey, requesterKey: requesterKey, expiry: expiry)
        guard deliverTransfer(.grant(grant: grant, peerPublicKeyB64: requesterKey), to: grant.ownerDeviceId) else {
            transfers.removeValue(forKey: id)?.expiry.cancel()
            closeChannel(grant.ownerDeviceId)
            return false
        }
        if !deliverTransfer(.grant(grant: grant, peerPublicKeyB64: ownerKey), to: requester) {
            closeChannel(requester)
            return false
        }
        let parties = [file.sourceDeviceId, requester]
        if parties.allSatisfy({ $0 == organizer || channels[$0]?.directSubscribed == true }) {
            transfers[id]?.direct = true
            for party in parties {
                let peer = party == requester ? file.sourceDeviceId : requester
                if party == organizer, let identity = organizerIdentity {
                    let link = SpaceDirectLink(grant: grant, identity: identity,
                        peerPublicKeyB64: party == requester ? ownerKey : requesterKey,
                        iceServers: iceServers) { [weak self] event in
                            await self?.directEvent(event, grant: grant, peer: peer)
                        }
                    transfers[id]?.link = link
                    Task { await link.start() }
                } else if !deliverTransfer(.connect(transferId: id, grantId: grant.grantId,
                                                    peerDeviceId: peer), to: party) {
                    endTransfer(id, reason: "disconnected")
                    return false
                }
            }
        }
        return true
    }

    private let directReplay = SharedSpaceGrantReplayGuard()
    private var directReadyHandler: (@Sendable (String) -> Void)?

    func setDirectReadyHandler(_ handler: (@Sendable (String) -> Void)?) {
        directReadyHandler = handler
    }

    func readyTransferIds() -> [String] {
        transfers.compactMap { $0.value.ready ? $0.key : nil }
    }

    private func directEvent(_ event: SpaceDirectEvent, grant: SpaceTransferGrant, peer: String) async {
        let id = grant.transferId
        guard let entry = transfers[id], entry.grant == grant, entry.link != nil else { return }
        switch event {
        case .signal(let signal):
            await routeDirect(signal, from: organizer)
        case .failed:
            endTransfer(id, reason: "disconnected")
        case .ready:
            guard !entry.ready, let index = cachedFileIndex, let identity = organizerIdentity else { return }
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            revalidateTransfers(in: index, nowMs: now)
            guard transfers[id] != nil else { return }
            if grant.ownerDeviceId == organizer {
                let context = SpaceTransferContext(organizerDeviceId: organizer,
                    organizerPublicKeyB64: identity.publicKeyB64, spaceId: invite.spaceId,
                    accessGeneration: index.space.accessGeneration, spaceExpiry: index.space.expiresAtMs,
                    ownerDeviceId: organizer, requesterDeviceId: peer, itemId: grant.itemId,
                    contentVersion: grant.contentVersion, transferId: id)
                do { try context.accept(grant, nowMs: now, replay: directReplay) }
                catch { endTransfer(id, reason: "denied"); return }
            }
            transfers[id]?.ready = true
            if grant.requesterDeviceId == organizer {
                transfers[id]?.renewal = grant.scheduleRenewal { [weak self] in
                    await self?.renewTransfer(id, grantId: grant.grantId, requester: grant.requesterDeviceId)
                }
            }
            directReadyHandler?(id)
            guard let link = transfers[id]?.link else { return }
            if grant.ownerDeviceId == organizer {
                let bindings = try? access.spaceStore.loadLocalBindings(spaceId: invite.spaceId)
                await link.serve(bindings?.first { $0.itemId == grant.itemId })
            } else if let sink = downloads[id] {
                await link.pull(sink.firstPull())
            }
        case .response(let frame):
            guard let sink = downloads[id], let link = transfers[id]?.link else { return }
            do {
                guard let job = try sink.accept(frame) else {
                    await link.pull(sink.offset)
                    return
                }
                let digest = try await job.value
                guard let index = cachedFileIndex else { throw SpaceDirectSignal.Bad.frame }
                revalidateTransfers(in: index, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
                guard transfers[id]?.grant == grant, transfers[id]?.ready == true, downloads[id] === sink else { return }
                try sink.publish(digest)
                endTransfer(id, reason: "cancelled")
            } catch {
                guard transfers[id]?.grant == grant, downloads[id] === sink else { return }
                downloads.removeValue(forKey: id)?.stop(discard: true, failed: true)
                endTransfer(id, reason: "cancelled")
            }
        }
    }

    private func routeDirect(_ signal: SpaceDirectSignal, from sender: String) async {
        let id = signal.transferId
        guard var entry = transfers[id], entry.direct, entry.grant.grantId == signal.grantId,
              sender == entry.grant.requesterDeviceId || sender == entry.grant.ownerDeviceId,
              let index = cachedFileIndex else { return }
        revalidateTransfers(in: index, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
        guard transfers[id] != nil else { return }
        let requester = sender == entry.grant.requesterDeviceId
        switch signal.kind {
        case "offer" where requester && !entry.offered: entry.offered = true
        case "answer" where !requester && entry.offered && !entry.answered: entry.answered = true
        case "ice" where entry.candidates < 128: entry.candidates += 1
        default: return
        }
        transfers[id] = entry
        let target = requester ? entry.grant.ownerDeviceId : entry.grant.requesterDeviceId
        if target == organizer {
            await entry.link?.receive(signal)
        } else if let channel = channels[target], channel.directSubscribed,
                  let data = try? signal.encode(), data.count <= channel.fileStatusMaxFrameBytes,
                  channel.transport.bufferedAmount + data.count <= 512 * 1024 {
            do { try channel.transport.send(data) }
            catch { endTransfer(id, reason: "disconnected") }
        } else { endTransfer(id, reason: "disconnected") }
    }

    private func expireTransfer(_ grant: SpaceTransferGrant) {
        guard transfers[grant.transferId]?.grant.grantId == grant.grantId else { return }
        endTransfer(grant.transferId, reason: "expired")
    }

    private func deliverTransfer(_ message: SpaceTransferControl, to id: String) -> Bool {
        if id == organizer {
            transferHandler?(message)
            return true
        }
        guard let channel = channels[id], channel.transferSubscribed,
              let bytes = try? message.encode(), bytes.count <= channel.fileStatusMaxFrameBytes,
              channel.transport.bufferedAmount + bytes.count <= 512 * 1024 else { return false }
        do { try channel.transport.send(bytes); return true } catch { return false }
    }

    private func endTransfer(_ id: String, reason: String) {
        guard let transfer = transfers.removeValue(forKey: id) else { return }
        downloads.removeValue(forKey: id)?.stop(discard: false)
        transfer.expiry.cancel()
        transfer.renewal?.cancel()
        if let link = transfer.link { Task { await link.close() } }
        for peer in [transfer.grant.ownerDeviceId, transfer.grant.requesterDeviceId] {
            if !deliverTransfer(.ended(transferId: id, reason: reason), to: peer) { closeChannel(peer) }
        }
    }

    private func endTransfers(reason: String, where matches: (SpaceTransferGrant) -> Bool) {
        for grant in activeTransferGrants() where matches(grant) {
            endTransfer(grant.transferId, reason: reason)
        }
    }

    private func revalidateTransfers(in index: SpaceFileCatalogIndex, nowMs: Int64) {
        for entry in Array(transfers.values) {
            let g = entry.grant
            guard g.accessGeneration == index.space.accessGeneration,
                  g.expiresAtMs > nowMs, g.expiresAtMs <= (index.space.expiresAtMs ?? .max),
                  transferKey(g.requesterDeviceId, in: index) == entry.requesterKey,
                  transferKey(g.ownerDeviceId, in: index) == entry.ownerKey,
                  let file = index.itemsById[g.itemId]?.file, file.sourceDeviceId == g.ownerDeviceId,
                  file.contentVersion == g.contentVersion,
                  fileAvailabilityTracker.evaluate(itemId: g.itemId, in: index,
                      requesterDeviceId: g.requesterDeviceId, nowMs: nowMs).canRequestDownload else {
                endTransfer(g.transferId, reason: "unavailable")
                continue
            }
        }
    }

    func invalidateOrganizerBinding(itemId: String) {
        guard !stopped else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard let index = ensureFileStatusIndex(nowMs: nowMs),
              let item = index.itemsById[itemId],
              item.kind == .file, !item.deleted,
              item.authorDeviceId == organizer,
              item.file?.sourceDeviceId == organizer else {
            return
        }
        let nextSeq = (organizerItemCheckSeq[itemId] ?? 0) + 1
        organizerItemCheckSeq[itemId] = nextSeq
        organizerItemCheckEpoch[itemId] = (organizerItemCheckEpoch[itemId] ?? 0) + 1
        fileAvailabilityTracker.invalidateBinding(
            ownerDeviceId: organizer,
            itemId: itemId,
            minNextSequence: nextSeq
        )
        broadcastFileStatusChanges(forItemIds: [itemId])
    }

    func reverifyOrganizerFiles(itemIds: [String]? = nil) async {
        guard !stopped, fileAvailabilityTracker.isOrganizerOnline else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard let index = ensureFileStatusIndex(nowMs: nowMs) else { return }
        ensureOrganizerCheckSession(for: index.space.accessGeneration, nowMs: nowMs)
        guard let sessionId = organizerCheckSessionId else { return }

        let targetIds: [String]
        if let itemIds {
            targetIds = itemIds
        } else {
            targetIds = index.fileItemIdsByOwner[organizer] ?? []
        }

        // Never inspect filesystem for files not owned by the organizer.
        var toVerify: [(item: SpaceItem, checkSeq: UInt64, epoch: UInt64)] = []
        var invalidatedIds: [String] = []
        for itemId in targetIds {
            guard let item = index.itemsById[itemId],
                  item.kind == .file, !item.deleted,
                  item.authorDeviceId == organizer,
                  let file = item.file,
                  file.sourceDeviceId == organizer,
                  file.availability == .available,
                  !file.contentVersion.isEmpty else {
                continue
            }
            let nextSeq = (organizerItemCheckSeq[itemId] ?? 0) + 1
            organizerItemCheckSeq[itemId] = nextSeq
            let nextEpoch = (organizerItemCheckEpoch[itemId] ?? 0) + 1
            organizerItemCheckEpoch[itemId] = nextEpoch
            fileAvailabilityTracker.invalidateBinding(
                ownerDeviceId: organizer,
                itemId: itemId,
                minNextSequence: nextSeq
            )
            invalidatedIds.append(itemId)
            toVerify.append((item, nextSeq, nextEpoch))
        }
        if !invalidatedIds.isEmpty {
            broadcastFileStatusChanges(forItemIds: invalidatedIds)
        }
        guard !toVerify.isEmpty else { return }

        // Load organizer local bindings ONCE per verification batch.
        let bindingsList: [SpaceLocalFileBinding]
        if let provider = organizerBindingsProvider {
            bindingsList = (try? provider(invite.spaceId)) ?? []
        } else {
            bindingsList = (try? access.spaceStore.loadLocalBindings(spaceId: invite.spaceId)) ?? []
        }
        var bindingsByItem: [String: SpaceLocalFileBinding] = [:]
        bindingsByItem.reserveCapacity(bindingsList.count)
        for binding in bindingsList where binding.spaceId == invite.spaceId {
            bindingsByItem[binding.itemId] = binding
        }
        let bindingsMap = bindingsByItem

        let spaceId = invite.spaceId
        let orgId = organizer
        let gen = index.space.accessGeneration
        let source = organizerFileSource

        let outcomes = await SpaceFileStatus.runBoundedVerifications(items: toVerify) { job -> (SpaceItem, UInt64, UInt64, SpaceFileVerificationReport, String?) in
            let binding = bindingsMap[job.item.itemId]
            let expectedFp = binding?.bindingFingerprint
            if let binding {
                let outcome = await SharedSpaceOriginalVerifier.verifyOwnedOriginalAsync(
                    spaceId: spaceId,
                    item: job.item,
                    localDeviceId: orgId,
                    binding: binding,
                    connectionId: sessionId,
                    accessGeneration: gen,
                    checkSequence: job.checkSeq,
                    nowMs: Int64(Date().timeIntervalSince1970 * 1000),
                    fileSource: source
                )
                switch outcome {
                case .checked(let report, _):
                    return (job.item, job.checkSeq, job.epoch, report, expectedFp)
                case .foreignOwnerNotInspected, .invalidItem:
                    let fallback = SpaceFileVerificationReport(
                        spaceId: spaceId,
                        itemId: job.item.itemId,
                        ownerDeviceId: orgId,
                        contentVersion: job.item.file?.contentVersion ?? "",
                        connectionId: sessionId,
                        accessGeneration: gen,
                        checkSequence: job.checkSeq,
                        health: .fileMoved,
                        checkedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                        bindingFingerprint: expectedFp
                    )
                    return (job.item, job.checkSeq, job.epoch, fallback, expectedFp)
                }
            } else {
                let missing = SpaceFileVerificationReport(
                    spaceId: spaceId,
                    itemId: job.item.itemId,
                    ownerDeviceId: orgId,
                    contentVersion: job.item.file?.contentVersion ?? "",
                    connectionId: sessionId,
                    accessGeneration: gen,
                    checkSequence: job.checkSeq,
                    health: .fileMoved,
                    checkedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                    bindingFingerprint: nil
                )
                return (job.item, job.checkSeq, job.epoch, missing, nil)
            }
        }

        // Re-check session, generation, epoch, and catalog item after await.
        guard !stopped, fileAvailabilityTracker.isOrganizerOnline,
              organizerCheckSessionId == sessionId,
              let liveIndex = ensureFileStatusIndex(nowMs: Int64(Date().timeIntervalSince1970 * 1000)),
              liveIndex.space.accessGeneration == gen else {
            return
        }
        var acceptedIds: [String] = []
        for (originalItem, _, epoch, report, expectedFp) in outcomes {
            guard organizerItemCheckEpoch[originalItem.itemId] == epoch else { continue }
            guard let liveItem = liveIndex.itemsById[originalItem.itemId],
                  !liveItem.deleted,
                  liveItem.authorDeviceId == orgId,
                  liveItem.file?.sourceDeviceId == orgId,
                  liveItem.file?.contentVersion == report.contentVersion,
                  liveItem.file?.availability == .available else {
                continue
            }
            let outcome = fileAvailabilityTracker.recordVerificationResult(
                report,
                authenticatedSenderDeviceId: orgId,
                in: liveIndex,
                expectedBindingId: expectedFp,
                nowMs: Int64(Date().timeIntervalSince1970 * 1000)
            )
            if case .accepted = outcome {
                fileStatusMetricsState.acceptedReports += 1
                acceptedIds.append(originalItem.itemId)
            } else {
                fileStatusMetricsState.rejectedReports += 1
            }
        }
        if !acceptedIds.isEmpty {
            broadcastFileStatusChanges(forItemIds: acceptedIds)
        }
    }

    private func allocateUniqueCheckSessionId(prefix: String = "fchk") -> String {
        var candidate = "\(prefix)-\(UUID().uuidString.lowercased())"
        while usedCheckSessionIds.contains(candidate) || candidate == organizerBinding {
            candidate = "\(prefix)-\(UUID().uuidString.lowercased())"
        }
        usedCheckSessionIds.insert(candidate)
        return candidate
    }

    private func loadOrganizerDocumentForFileStatus(nowMs: Int64) throws -> SharedSpaceDocument {
        fileStatusMetricsState.documentLoads += 1
        return try access.authorizedDocument(spaceId: invite.spaceId, requesterDeviceId: organizer, nowMs: nowMs)
    }

    private func ensureFileStatusIndex(nowMs: Int64) -> SpaceFileCatalogIndex? {
        if let cachedFileIndex, !fileIndexDirty {
            if let exp = cachedFileIndex.space.expiresAtMs, nowMs >= exp {
                fileIndexDirty = true
            } else {
                return cachedFileIndex
            }
        }
        guard let doc = try? loadOrganizerDocumentForFileStatus(nowMs: nowMs) else {
            return nil
        }
        syncFileStatusIndex(doc, forceGenerationReset: false)
        return cachedFileIndex
    }

    private func ensureOrganizerCheckSession(for generation: UInt64, nowMs: Int64) {
        if organizerCheckSessionId != nil && organizerVerifyGeneration == generation {
            return
        }
        organizerVerifyTask?.cancel()
        organizerVerifyTask = nil
        if let old = organizerCheckSessionId {
            _ = fileAvailabilityTracker.markOwnerDisconnected(ownerDeviceId: organizer, connectionId: old)
        }
        let sessionId = allocateUniqueCheckSessionId(prefix: "org-fchk")
        organizerCheckSessionId = sessionId
        organizerVerifyGeneration = generation
        organizerItemCheckEpoch.removeAll()
        organizerItemCheckSeq.removeAll()
        _ = fileAvailabilityTracker.markOwnerConnected(
            ownerDeviceId: organizer,
            connectionId: sessionId,
            accessGeneration: generation,
            nowMs: nowMs
        )
    }

    private func syncFileStatusIndex(_ doc: SharedSpaceDocument, forceGenerationReset: Bool) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let prevGen = cachedIndexGeneration
        let newGen = doc.space.accessGeneration
        let index = SpaceFileCatalogIndex(document: doc, spaceClosed: doc.space.state == .closed)
        cachedFileIndex = index
        cachedIndexRevision = doc.space.catalogRevision
        cachedIndexGeneration = newGen
        fileIndexDirty = false

        let generationChanged = forceGenerationReset || (prevGen != nil && prevGen != newGen)
        if generationChanged {
            endTransfers(reason: "revoked") { _ in true }
            for id in Array(channels.keys) {
                channels[id]?.directSubscribed = false
                channels[id]?.transferSubscribed = false
                if let oldSession = channels[id]?.fileStatusCheckSessionId {
                    _ = fileAvailabilityTracker.markOwnerDisconnected(ownerDeviceId: id, connectionId: oldSession)
                }
                channels[id]?.fileStatusSubscribed = false
                channels[id]?.fileStatusCheckSessionId = nil
                channels[id]?.fileStatusGeneration = nil
                channels[id]?.fileStatusPendingSnapshot = nil
                channels[id]?.fileStatusQueue.removeAll()
                channels[id]?.fileStatusQueueHead = 0
                channels[id]?.fileStatusQueueBytes = 0
                channels[id]?.fileStatusNeedsResync = false
            }
            ensureOrganizerCheckSession(for: newGen, nowMs: nowMs)
            rebuildPublicFileStatuses(in: index, emitHandlerSnapshot: true, nowMs: nowMs)
            scheduleOrganizerReverifyIfNeeded(for: index)
            return
        }

        if organizerCheckSessionId == nil {
            ensureOrganizerCheckSession(for: newGen, nowMs: nowMs)
            rebuildPublicFileStatuses(in: index, emitHandlerSnapshot: true, nowMs: nowMs)
            scheduleOrganizerReverifyIfNeeded(for: index)
            return
        }

        if prevGen == nil {
            rebuildPublicFileStatuses(in: index, emitHandlerSnapshot: true, nowMs: nowMs)
            scheduleOrganizerReverifyIfNeeded(for: index)
            return
        }

        revalidateTransfers(in: index, nowMs: nowMs)
        // Same generation: compute diff strictly for file items that changed or were removed.
        let prevIds = Set(lastPublicFileStatuses.keys)
        let currIds = Set(index.fileItemIds)
        let removedIds = Array(prevIds.subtracting(currIds)).sorted()
        var changedEntries: [SpaceFileStatus.PublicEntry] = []
        var newOrganizerFiles: [String] = []
        for itemId in index.fileItemIds {
            guard let item = index.itemsById[itemId] else { continue }
            let res = fileAvailabilityTracker.evaluate(
                itemId: itemId,
                in: index,
                requesterDeviceId: organizer,
                nowMs: nowMs
            )
            guard let entry = SpaceFileStatus.PublicEntry.from(item: item, resolution: res) else { continue }
            if lastPublicFileStatuses[itemId] != entry {
                lastPublicFileStatuses[itemId] = entry
                changedEntries.append(entry)
                if item.authorDeviceId == organizer,
                   item.file?.sourceDeviceId == organizer,
                   item.file?.availability == .available,
                   res.verificationState == .pending {
                    newOrganizerFiles.append(itemId)
                }
            }
        }
        for id in removedIds {
            lastPublicFileStatuses.removeValue(forKey: id)
        }
        if !changedEntries.isEmpty || !removedIds.isEmpty {
            broadcastFileStatusDelta(
                spaceId: index.space.spaceId,
                accessGeneration: newGen,
                changedEntries: changedEntries,
                removedItemIds: removedIds
            )
        }
        if !newOrganizerFiles.isEmpty {
            scheduleOrganizerReverify(itemIds: newOrganizerFiles)
        }
    }

    private func scheduleOrganizerReverifyIfNeeded(for index: SpaceFileCatalogIndex) {
        let orgFiles = index.fileItemIdsByOwner[organizer] ?? []
        guard !orgFiles.isEmpty else { return }
        scheduleOrganizerReverify(itemIds: orgFiles)
    }

    private func scheduleOrganizerReverify(itemIds: [String]) {
        guard !stopped, !itemIds.isEmpty else { return }
        organizerVerifyTask?.cancel()
        organizerVerifyTask = Task { [weak self] in
            guard let self else { return }
            await self.reverifyOrganizerFiles(itemIds: itemIds)
        }
    }

    private func rebuildPublicFileStatuses(
        in index: SpaceFileCatalogIndex,
        emitHandlerSnapshot: Bool,
        nowMs: Int64
    ) {
        var nextMap: [String: SpaceFileStatus.PublicEntry] = [:]
        nextMap.reserveCapacity(index.fileItemIds.count)
        for itemId in index.fileItemIds {
            guard let item = index.itemsById[itemId] else { continue }
            let res = fileAvailabilityTracker.evaluate(
                itemId: itemId,
                in: index,
                requesterDeviceId: organizer,
                nowMs: nowMs
            )
            if let entry = SpaceFileStatus.PublicEntry.from(item: item, resolution: res) {
                nextMap[itemId] = entry
            }
        }
        lastPublicFileStatuses = nextMap
        if emitHandlerSnapshot, let handler = fileStatusHandler {
            var live: [String: SpaceLiveFileStatus] = [:]
            live.reserveCapacity(nextMap.count)
            for (k, v) in nextMap { live[k] = v.toLiveStatus() }
            handler(.snapshot(live, accessGeneration: index.space.accessGeneration, statusSeq: fileStatusSeq))
        }
    }

    private func handleFileStatusMessage(
        type: String,
        data: Data,
        object: [String: Any],
        id: String,
        channel: Channel
    ) {
        guard !stopped, channel.verified, channel.catalogVersion == 2, channel.nextOffset == nil else {
            return
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        switch type {
        case SpaceFileStatus.subscribeType:
            guard let sub = SpaceFileStatus.SubscribeFrame.decode(data, maxBytes: min(SpaceFileStatus.Limits.maxControlFrameBytes, channel.transport.negotiatedMaxMessageSize)) else {
                return
            }
            guard let index = ensureFileStatusIndex(nowMs: nowMs),
                  let member = index.membersById[id],
                  member.status == .approved,
                  member.accessGeneration == index.space.accessGeneration,
                  member.publicKeyB64 == channel.verifiedKey,
                  sub.accessGeneration == index.space.accessGeneration else {
                return
            }
            let maxFrame = min(
                SpaceFileStatus.Limits.maxFrameBytes,
                channel.transport.negotiatedMaxMessageSize > 0
                    ? channel.transport.negotiatedMaxMessageSize
                    : SpaceFileStatus.Limits.maxFrameBytes
            )
            channels[id]?.fileStatusMaxFrameBytes = maxFrame
            let sessionId: String
            var isNewOwnerSession = false
            if let existing = channels[id]?.fileStatusCheckSessionId,
               channels[id]?.fileStatusGeneration == index.space.accessGeneration {
                sessionId = existing
            } else {
                sessionId = allocateUniqueCheckSessionId()
                isNewOwnerSession = true
                channels[id]?.fileStatusCheckSessionId = sessionId
                channels[id]?.fileStatusGeneration = index.space.accessGeneration
                channels[id]?.fileStatusSubscribed = true
                _ = fileAvailabilityTracker.markOwnerConnected(
                    ownerDeviceId: id,
                    connectionId: sessionId,
                    accessGeneration: index.space.accessGeneration,
                    nowMs: nowMs
                )
            }
            if isNewOwnerSession {
                broadcastFileStatusChanges(forOwner: id, excludingSubscriberId: id)
            }
            if let sessionData = SpaceFileStatus.SessionFrame(
                spaceId: index.space.spaceId,
                accessGeneration: index.space.accessGeneration,
                checkSessionId: sessionId
            ).encoded(maxBytes: min(SpaceFileStatus.Limits.maxControlFrameBytes, maxFrame)) {
                do {
                    try channel.transport.send(sessionData)
                    fileStatusMetricsState.bytesSent += sessionData.count
                } catch {
                    if channels[id]?.nonce == channel.nonce { closeChannel(id) }
                    return
                }
            }
            startFileStatusSnapshot(for: id, nonce: channel.nonce, index: index)

        case SpaceFileStatus.reportType:
            guard let frame = SpaceFileStatus.ReportFrame.decode(data, maxBytes: min(SpaceFileStatus.Limits.maxFrameBytes, max(channel.fileStatusMaxFrameBytes, 1))),
                  let index = ensureFileStatusIndex(nowMs: nowMs),
                  channel.fileStatusSubscribed,
                  let checkSessionId = channel.fileStatusCheckSessionId,
                  channel.fileStatusGeneration == index.space.accessGeneration,
                  frame.spaceId == index.space.spaceId,
                  frame.accessGeneration == index.space.accessGeneration,
                  frame.checkSessionId == checkSessionId else {
                fileStatusMetricsState.rejectedReports += 1
                return
            }
            var acceptedIds: [String] = []
            for reportItem in frame.reports {
                let report = SpaceFileVerificationReport(
                    spaceId: index.space.spaceId,
                    itemId: reportItem.itemId,
                    ownerDeviceId: id,
                    contentVersion: reportItem.contentVersion,
                    connectionId: checkSessionId,
                    accessGeneration: index.space.accessGeneration,
                    checkSequence: reportItem.checkSequence,
                    health: reportItem.health,
                    checkedAtMs: reportItem.checkedAtMs,
                    bindingFingerprint: reportItem.bindingFingerprint
                )
                let outcome = fileAvailabilityTracker.recordVerificationResult(
                    report,
                    authenticatedSenderDeviceId: id,
                    in: index,
                    nowMs: nowMs
                )
                if case .accepted = outcome {
                    fileStatusMetricsState.acceptedReports += 1
                    acceptedIds.append(reportItem.itemId)
                } else {
                    fileStatusMetricsState.rejectedReports += 1
                }
            }
            if !acceptedIds.isEmpty {
                broadcastFileStatusChanges(forItemIds: acceptedIds)
            }

        case SpaceFileStatus.invalidateType:
            guard let frame = SpaceFileStatus.InvalidateFrame.decode(data, maxBytes: min(SpaceFileStatus.Limits.maxInvalidateFrameBytes, max(channel.fileStatusMaxFrameBytes, 1))),
                  let index = ensureFileStatusIndex(nowMs: nowMs),
                  channel.fileStatusSubscribed,
                  let checkSessionId = channel.fileStatusCheckSessionId,
                  channel.fileStatusGeneration == index.space.accessGeneration,
                  frame.spaceId == index.space.spaceId,
                  frame.accessGeneration == index.space.accessGeneration,
                  frame.checkSessionId == checkSessionId else {
                fileStatusMetricsState.rejectedReports += 1
                return
            }
            var invalidatedIds: [String] = []
            for inv in frame.items {
                guard let item = index.itemsById[inv.itemId],
                      item.kind == .file, !item.deleted,
                      item.authorDeviceId == id,
                      item.file?.sourceDeviceId == id else {
                    fileStatusMetricsState.rejectedReports += 1
                    continue
                }
                fileAvailabilityTracker.invalidateBinding(
                    ownerDeviceId: id,
                    itemId: inv.itemId,
                    minNextSequence: inv.minCheckSequence
                )
                invalidatedIds.append(inv.itemId)
            }
            if !invalidatedIds.isEmpty {
                broadcastFileStatusChanges(forItemIds: invalidatedIds)
            }

        default:
            break
        }
    }

    private func broadcastFileStatusChanges(forOwner ownerId: String, excludingSubscriberId: String? = nil) {
        guard let index = cachedFileIndex,
              let itemIds = index.fileItemIdsByOwner[ownerId], !itemIds.isEmpty else {
            return
        }
        broadcastFileStatusChanges(forItemIds: itemIds, excludingSubscriberId: excludingSubscriberId)
    }

    private func broadcastFileStatusChanges(forItemIds itemIds: [String], excludingSubscriberId: String? = nil) {
        guard let index = cachedFileIndex else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        var changedEntries: [SpaceFileStatus.PublicEntry] = []
        var removedIds: [String] = []
        var seen = Set<String>()
        for itemId in itemIds where seen.insert(itemId).inserted {
            guard let item = index.itemsById[itemId], item.kind == .file else {
                if lastPublicFileStatuses.removeValue(forKey: itemId) != nil {
                    removedIds.append(itemId)
                }
                continue
            }
            let res = fileAvailabilityTracker.evaluate(
                itemId: itemId,
                in: index,
                requesterDeviceId: organizer,
                nowMs: nowMs
            )
            guard let entry = SpaceFileStatus.PublicEntry.from(item: item, resolution: res) else {
                if lastPublicFileStatuses.removeValue(forKey: itemId) != nil {
                    removedIds.append(itemId)
                }
                continue
            }
            if lastPublicFileStatuses[itemId] != entry {
                lastPublicFileStatuses[itemId] = entry
                changedEntries.append(entry)
            }
        }
        if !changedEntries.isEmpty || !removedIds.isEmpty {
            broadcastFileStatusDelta(
                spaceId: index.space.spaceId,
                accessGeneration: index.space.accessGeneration,
                changedEntries: changedEntries,
                removedItemIds: removedIds,
                excludingSubscriberId: excludingSubscriberId
            )
        }
    }

    private func broadcastFileStatusDelta(
        spaceId: String,
        accessGeneration: UInt64,
        changedEntries: [SpaceFileStatus.PublicEntry],
        removedItemIds: [String],
        excludingSubscriberId: String? = nil
    ) {
        if !transfers.isEmpty, let index = cachedFileIndex {
            revalidateTransfers(in: index, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
        }
        let subscriberIds = Array(channels.keys)
        var targetLimit = SpaceFileStatus.Limits.maxFrameBytes
        for id in subscriberIds where id != excludingSubscriberId {
            guard let ch = channels[id],
                  ch.verified,
                  ch.fileStatusSubscribed,
                  ch.fileStatusGeneration == accessGeneration else {
                continue
            }
            targetLimit = min(targetLimit, max(512, ch.fileStatusMaxFrameBytes))
        }
        guard let built = SpaceFileStatus.buildDeltaFrames(
            spaceId: spaceId,
            accessGeneration: accessGeneration,
            startSeq: fileStatusSeq,
            entries: changedEntries,
            removedItemIds: removedItemIds,
            maxFrameBytes: targetLimit
        ) else {
            return
        }
        fileStatusSeq = built.endSeq
        if let handler = fileStatusHandler {
            let liveChanged = changedEntries.map { $0.toLiveStatus() }
            handler(.updated(
                changed: liveChanged,
                removedItemIds: removedItemIds,
                accessGeneration: accessGeneration,
                statusSeq: fileStatusSeq
            ))
        }
        guard !built.frames.isEmpty else { return }
        var failed: [(String, String)] = []
        for id in subscriberIds {
            if id == excludingSubscriberId { continue }
            guard let ch = channels[id],
                  ch.verified,
                  ch.fileStatusSubscribed,
                  ch.fileStatusGeneration == accessGeneration else {
                continue
            }
            if !enqueueFileStatusDeltas(built.frames, for: id) {
                failed.append((id, ch.nonce))
            }
        }
        for (id, nonce) in failed where channels[id]?.nonce == nonce {
            closeChannel(id)
        }
    }

    private func startFileStatusSnapshot(for id: String, nonce: String, index: SpaceFileCatalogIndex) {
        guard let ch = channels[id], ch.nonce == nonce, ch.fileStatusSubscribed else { return }
        let sortedIds = lastPublicFileStatuses.keys.sorted()
        var entries: [SpaceFileStatus.PublicEntry] = []
        entries.reserveCapacity(sortedIds.count)
        for itemId in sortedIds {
            if let entry = lastPublicFileStatuses[itemId] {
                entries.append(entry)
            }
        }
        fileStatusNextSnapshotId += 1
        let snapshotId = fileStatusNextSnapshotId
        let maxFrame = ch.fileStatusMaxFrameBytes
        guard let ranges = SpaceFileStatus.computeSnapshotPageRanges(
            spaceId: index.space.spaceId,
            accessGeneration: index.space.accessGeneration,
            snapshotId: snapshotId,
            statusSeq: fileStatusSeq,
            entries: entries,
            maxFrameBytes: maxFrame
        ) else {
            return
        }
        channels[id]?.fileStatusNeedsResync = false
        channels[id]?.fileStatusQueue.removeAll()
        channels[id]?.fileStatusQueueHead = 0
        channels[id]?.fileStatusQueueBytes = 0
        channels[id]?.fileStatusPendingSnapshot = PendingStatusSnapshot(
            snapshotId: snapshotId,
            statusSeq: fileStatusSeq,
            accessGeneration: index.space.accessGeneration,
            entries: entries,
            pageRanges: ranges,
            nextPageIndex: 0
        )
        pumpFileStatusSubscriber(id: id, nonce: nonce)
    }

    private func enqueueFileStatusDeltas(_ frames: [Data], for id: String) -> Bool {
        guard var ch = channels[id], ch.fileStatusSubscribed else { return true }
        if ch.fileStatusNeedsResync {
            return true
        }
        let nonce = ch.nonce
        let highWater = SpaceFileStatus.Limits.transportHighWaterBytes
        let maxFrames = SpaceFileStatus.Limits.maxSubscriberQueueFrames
        let maxBytes = SpaceFileStatus.Limits.maxSubscriberQueueBytes

        for frame in frames {
            let queueEmpty = ch.fileStatusQueueHead >= ch.fileStatusQueue.count
            if ch.fileStatusPendingSnapshot == nil && queueEmpty && ch.transport.bufferedAmount + frame.count <= highWater {
                do {
                    try ch.transport.send(frame)
                    fileStatusMetricsState.deltaFramesSent += 1
                    fileStatusMetricsState.bytesSent += frame.count
                } catch {
                    channels[id] = ch
                    return false
                }
                continue
            }
            let queuedCount = ch.fileStatusQueue.count - ch.fileStatusQueueHead
            if queuedCount + 1 > maxFrames || ch.fileStatusQueueBytes + frame.count > maxBytes {
                ch.fileStatusPendingSnapshot = nil
                ch.fileStatusQueue.removeAll()
                ch.fileStatusQueueHead = 0
                ch.fileStatusQueueBytes = 0
                ch.fileStatusNeedsResync = true
                fileStatusMetricsState.subscriberQueueOverflows += 1
                ch.transport.setBufferedAmountLowThreshold(highWater / 2)
                channels[id] = ch
                return true
            }
            ch.fileStatusQueue.append(frame)
            ch.fileStatusQueueBytes += frame.count
            let newCount = ch.fileStatusQueue.count - ch.fileStatusQueueHead
            if newCount > fileStatusMetricsState.maxSubscriberQueueFrames {
                fileStatusMetricsState.maxSubscriberQueueFrames = newCount
            }
            if ch.fileStatusQueueBytes > fileStatusMetricsState.maxSubscriberQueueBytes {
                fileStatusMetricsState.maxSubscriberQueueBytes = ch.fileStatusQueueBytes
            }
            ch.transport.setBufferedAmountLowThreshold(highWater / 2)
        }
        channels[id] = ch
        pumpFileStatusSubscriber(id: id, nonce: nonce)
        return true
    }

    private func pumpFileStatusSubscriber(id: String, nonce: String) {
        guard var ch = channels[id], ch.nonce == nonce, ch.fileStatusSubscribed else { return }
        let highWater = SpaceFileStatus.Limits.transportHighWaterBytes
        if ch.fileStatusNeedsResync {
            if ch.transport.bufferedAmount <= highWater / 2, let index = cachedFileIndex {
                channels[id] = ch
                startFileStatusSnapshot(for: id, nonce: nonce, index: index)
            } else {
                ch.transport.setBufferedAmountLowThreshold(highWater / 2)
                channels[id] = ch
            }
            return
        }

        while var snap = ch.fileStatusPendingSnapshot, snap.nextPageIndex < snap.pageRanges.count {
            let range = snap.pageRanges[snap.nextPageIndex]
            let slice = Array(snap.entries[range])
            guard let data = SpaceFileStatus.SnapshotFrame(
                spaceId: invite.spaceId,
                accessGeneration: snap.accessGeneration,
                snapshotId: snap.snapshotId,
                statusSeq: snap.statusSeq,
                pageIndex: snap.nextPageIndex,
                totalPages: snap.pageRanges.count,
                entries: slice
            ).encoded(maxBytes: ch.fileStatusMaxFrameBytes) else {
                ch.fileStatusPendingSnapshot = nil
                ch.fileStatusNeedsResync = true
                channels[id] = ch
                return
            }
            if snap.nextPageIndex > 0 && ch.transport.bufferedAmount + data.count > highWater {
                ch.transport.setBufferedAmountLowThreshold(highWater / 2)
                channels[id] = ch
                return
            }
            do {
                try ch.transport.send(data)
                fileStatusMetricsState.snapshotFramesSent += 1
                fileStatusMetricsState.bytesSent += data.count
            } catch {
                channels[id] = ch
                closeChannel(id)
                return
            }
            snap.nextPageIndex += 1
            ch.fileStatusPendingSnapshot = snap.nextPageIndex < snap.pageRanges.count ? snap : nil
        }

        while ch.fileStatusQueueHead < ch.fileStatusQueue.count {
            let frame = ch.fileStatusQueue[ch.fileStatusQueueHead]
            if ch.transport.bufferedAmount + frame.count > highWater {
                ch.transport.setBufferedAmountLowThreshold(highWater / 2)
                break
            }
            do {
                try ch.transport.send(frame)
                fileStatusMetricsState.deltaFramesSent += 1
                fileStatusMetricsState.bytesSent += frame.count
            } catch {
                channels[id] = ch
                closeChannel(id)
                return
            }
            ch.fileStatusQueueHead += 1
            ch.fileStatusQueueBytes -= frame.count
        }
        if ch.fileStatusQueueHead >= ch.fileStatusQueue.count {
            ch.fileStatusQueue.removeAll(keepingCapacity: false)
            ch.fileStatusQueueHead = 0
            ch.fileStatusQueueBytes = 0
        } else if ch.fileStatusQueueHead >= 32 {
            ch.fileStatusQueue.removeFirst(ch.fileStatusQueueHead)
            ch.fileStatusQueueHead = 0
        }
        channels[id] = ch
    }

    #if DEBUG
    static func makeForTesting(
        invite: SharedSpaceInviteLink,
        organizer: String,
        access: SharedSpaceAccessController,
        identity: SharedSpaceDeviceIdentity? = nil
    ) -> SharedSpaceHostSession {
        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: URL(string: "ws://127.0.0.1:1/test")!)
        return SharedSpaceHostSession(socket: socket, access: access, organizer: organizer,
                                      invite: invite, identity: identity)
    }

    func setTestNotify(_ callback: (@MainActor @Sendable () -> Void)?) {
        notify = callback
    }

    func attachTestChannel(
        id: String,
        nonce: String,
        transport: any P2PDataChannelTransport,
        verified: Bool = true,
        verifiedKey: String? = nil,
        catalogVersion: Int? = nil
    ) {
        guard nonce != organizerBinding, !nonce.hasPrefix("local-organizer-") else { return }
        var channel = Channel(nonce: nonce, transport: transport)
        channel.verified = verified
        channel.verifiedKey = verifiedKey
        channel.catalogVersion = catalogVersion
        channels[id] = channel
    }

    func deliverTestEvent(_ event: P2PTransportEvent, id: String, nonce: String) async -> Bool {
        await handleEvent(event, id: id, nonce: nonce)
    }

    func closeTestChannel(_ id: String) {
        closeChannel(id)
    }

    func isChannelOpen(_ id: String, nonce: String? = nil) -> Bool {
        guard let channel = channels[id] else { return false }
        return nonce == nil || channel.nonce == nonce
    }

    func testCheckSessionId(for id: String) -> String? {
        channels[id]?.fileStatusCheckSessionId
    }

    func testOrganizerCheckSessionId() -> String? {
        organizerCheckSessionId
    }

    func testSetFileStatusMaxFrameBytes(_ bytes: Int, for id: String) {
        channels[id]?.fileStatusMaxFrameBytes = bytes
    }

    func testIsStopped() -> Bool {
        stopped
    }
    #endif
}
