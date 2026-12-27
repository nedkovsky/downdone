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
    private var catalogTransport: (any P2PDataChannelTransport)?
    private var moves = Set<String>()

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

extension SharedSpaceGuestSession {
    struct CatalogItem: Decodable, Sendable {
        let itemId, authorDeviceId, title: String
        let kind: SpaceItemKind
        let noteText, linkUrl, ownerDisplayName, availability: String?
        let itemRevision, accessGeneration, zoneId: String?
        let deleted: Bool?
        let fileSizeBytes: Int64?
        let boardX, boardY, boardWidth, boardHeight: Double?
        let boardZIndex: Int?

        fileprivate func validate() throws {
            guard deleted != true else { throw Failure.invalidMessage }
            try SharedSpaceValidator.validateIdentifier(itemId, field: "item_id")
            try SharedSpaceValidator.validateIdentifier(authorDeviceId, field: "author_device_id")
            _ = try SharedSpaceValidator.validateTitle(title)
            if let noteText { try SharedSpaceValidator.validateNoteText(noteText) }
            if let linkUrl { _ = try SharedSpaceValidator.validateLinkURL(linkUrl) }
            if let ownerDisplayName { _ = try SharedSpaceValidator.validateDeviceName(ownerDisplayName) }
            if let fileSizeBytes, fileSizeBytes < 0 { throw Failure.invalidMessage }
            if boardX != nil || boardY != nil || boardWidth != nil || boardHeight != nil || boardZIndex != nil {
                guard let boardX, let boardY, let boardWidth, let boardHeight, let boardZIndex,
                      SpaceBoardPosition(x: boardX, y: boardY, width: boardWidth, height: boardHeight,
                                         zIndex: boardZIndex).isValidCanvasFrame else { throw Failure.invalidMessage }
            }
        }

        fileprivate func canReplace(_ old: Self, generation: UInt64?) -> Bool {
            guard zoneId == nil, old.zoneId == nil, authorDeviceId == old.authorDeviceId,
                  kind == old.kind, (try? validate()) != nil else { return false }
            guard let generation else { return true }
            guard accessGeneration == String(generation), let raw = itemRevision,
                  let value = UInt64(raw), String(value) == raw,
                  let prior = old.itemRevision.flatMap(UInt64.init) else { return false }
            return value > prior
        }
    }

    struct CatalogZone: Decodable, Sendable {
        let zoneId, title, revision: String
        let boardX, boardY, boardWidth, boardHeight: Double
        let boardZIndex: Int

        fileprivate func validate() throws {
            try SharedSpaceValidator.validateIdentifier(zoneId, field: "zone_id")
            _ = try SharedSpaceValidator.validateTitle(title)
            guard let value = UInt64(revision), value > 0, String(value) == revision,
                  SpaceBoardPosition(x: boardX, y: boardY, width: boardWidth, height: boardHeight,
                                     zIndex: boardZIndex).isValidCanvasFrame else { throw Failure.invalidMessage }
        }
    }

    struct Snapshot: Sendable {
        let revision: UInt64
        let title: String
        let preferredView: SpaceViewMode
        let pageCount: Int
        let items: [CatalogItem]
        let zones: [CatalogZone]
        let accessGeneration: UInt64?
    }

    enum CatalogEvent: Sendable {
        case checking, waitingForApproval
        case admitted(Admission)
        case snapshot(Snapshot)
        case moveResult(id: String, status: String)
        case ended(String)
    }

    private struct CatalogPage: Decodable {
        struct Header: Decodable, Equatable {
            let title: String
            let preferredView: SpaceViewMode
        }
        let type, revision: String
        let space: Header
        let offset: Int
        let next: Int?
        let items: [CatalogItem]
        let catalogVersion: Int?
        let zones: [CatalogZone]?
        let spaceId, accessGeneration: String?
    }

    /// A v2 offset counts zone slots before item slots (including tombstones).
    struct CatalogReader {
        private let expectedSpaceId: String?
        private var spaceId: String?
        private var generation: UInt64?
        private var revision: UInt64?
        private var header: CatalogPage.Header?
        private var offset = 0
        private var pageCount = 0
        private var restarts = 0
        private var bytes = 0
        private var ids = Set<String>()
        private var zoneIds = Set<String>()
        private var items = [CatalogItem]()
        private var zones = [CatalogZone]()
        private var finished = false

        init(expectedSpaceId: String? = nil) { self.expectedSpaceId = expectedSpaceId }
        static let firstRequest = Data(#"{"type":"SPACE_SYNC_REQUEST","catalog_version":2}"#.utf8)
        enum Result { case request(Data), complete(Snapshot) }

        mutating func append(_ data: Data) throws -> Result {
            let limits = SharedSpaceLimits.current
            guard !finished, data.count <= min(limits.maxMessageBytes, 65_536),
                  data.count <= 16 * 1024 * 1024 - bytes else { throw Failure.invalidMessage }
            bytes += data.count
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let frame = try decoder.decode(CatalogPage.self, from: data)
            let incomingZones = frame.zones ?? []
            let count = incomingZones.count + frame.items.count
            guard frame.type == "SPACE_CATALOG_SNAPSHOT",
                  let rev = UInt64(frame.revision), String(rev) == frame.revision,
                  count <= limits.snapshotPageSize else { throw Failure.invalidMessage }
            let access = frame.accessGeneration.flatMap(UInt64.init)
            if let version = frame.catalogVersion {
                guard version == 2, frame.zones != nil, let id = frame.spaceId,
                      expectedSpaceId == nil || expectedSpaceId == id,
                      let access, String(access) == frame.accessGeneration else { throw Failure.invalidMessage }
                try SharedSpaceValidator.validateIdentifier(id, field: "space_id")
            } else {
                guard frame.zones == nil, frame.spaceId == nil, frame.accessGeneration == nil else {
                    throw Failure.invalidMessage
                }
            }
            if let previous = revision {
                guard frame.spaceId == spaceId else { throw Failure.invalidMessage }
                if previous != rev || generation != access {
                    guard rev >= previous, (access ?? 0) >= (generation ?? 0),
                          frame.offset == 0, restarts < 3 else { throw Failure.invalidMessage }
                    restarts += 1
                    ids.removeAll()
                    zoneIds.removeAll()
                    items.removeAll()
                    zones.removeAll()
                    header = nil
                    pageCount = 0
                    offset = 0
                }
            }
            guard frame.offset == offset, header == nil || header == frame.space,
                  incomingZones.isEmpty || offset == zones.count,
                  zones.count + incomingZones.count <= limits.maxItemsPerSpace else { throw Failure.invalidMessage }
            _ = try SharedSpaceValidator.validateTitle(frame.space.title)
            header = frame.space
            revision = rev
            generation = access
            spaceId = frame.spaceId
            pageCount += 1
            for zone in incomingZones {
                try zone.validate()
                guard zoneIds.insert(zone.zoneId).inserted else { throw Failure.invalidMessage }
                zones.append(zone)
            }
            let cap = zones.count + limits.maxItemsPerSpace
            guard offset + count <= cap else { throw Failure.invalidMessage }
            for item in frame.items {
                try item.validate()
                if access != nil {
                    guard let raw = item.itemRevision, let value = UInt64(raw), String(value) == raw,
                          item.accessGeneration == frame.accessGeneration else { throw Failure.invalidMessage }
                    if let id = item.zoneId {
                        guard zoneIds.contains(id), item.boardX != nil else { throw Failure.invalidMessage }
                    }
                }
                guard ids.insert(item.itemId).inserted else { throw Failure.invalidMessage }
                items.append(item)
            }
            if let next = frame.next {
                guard count > 0, next >= offset + count, next < cap else { throw Failure.invalidMessage }
                offset = next
                var request: [String: Any] = [
                    "type": "SPACE_SYNC_REQUEST", "offset": next, "revision": frame.revision, "catalog_version": 2
                ]
                request["access_generation"] = frame.accessGeneration
                return .request(try JSONSerialization.data(withJSONObject: request))
            }
            finished = true
            return .complete(Snapshot(revision: rev, title: frame.space.title,
                                      preferredView: frame.space.preferredView, pageCount: pageCount,
                                      items: items, zones: zones, accessGeneration: access))
        }
    }

    @discardableResult
    func move(_ item: CatalogItem, x: Double, y: Double) throws -> String {
        guard let transport = catalogTransport, stopped == nil, transport.isOpen,
              moves.count < 16, item.zoneId == nil, x.isFinite, y.isFinite,
              let width = item.boardWidth, let height = item.boardHeight, let z = item.boardZIndex,
              let revision = UInt64(item.itemRevision ?? ""),
              let generation = UInt64(item.accessGeneration ?? "") else { throw Failure.invalidMessage }
        let position = SpaceBoardPosition(x: x, y: y, width: width, height: height, zIndex: z)
        let payload = SharedSpaceMoveItemPayload(parentFolderId: nil, boardPosition: position)
        let op = try identity.signOperation(SpaceOperation(
            opId: "op-" + UUID().uuidString.lowercased(), spaceId: spaceId, sequence: nil,
            authorDeviceId: identity.deviceId, baseItemRevision: revision, action: .moveItem,
            targetItemId: item.itemId, accessGeneration: generation,
            createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            payloadJson: String(decoding: try JSONEncoder().encode(payload), as: UTF8.self), signatureB64: ""))
        let frame = ["type": "SPACE_MOVE", "operation": String(decoding: try JSONEncoder().encode(op), as: UTF8.self)]
        let data = try JSONEncoder().encode(frame)
        guard data.count <= 4096 else { throw Failure.invalidMessage }
        try transport.send(data)
        moves.insert(op.opId)
        return op.opId
    }

    private struct Change: Decodable {
        let type: String
        let revision: String
        let base: String?
        let replacement: CatalogItem?
    }

    private enum Input: Sendable { case guest(Event), channel(P2PTransportEvent) }

    /// Maintains the signaling connection after delivery so host pause and revocation still take effect.
    func runCatalog(onEvent: @Sendable (CatalogEvent) async -> Void) async throws {
        guard !started, stopped == nil else { throw Failure.alreadyStarted }
        let (events, queue) = AsyncStream<Input>.makeStream(bufferingPolicy: .bufferingOldest(96))
        let signals = Task {
            do {
                try await run { event in
                    if case .dropped = queue.yield(.guest(event)) { queue.finish() }
                }
            } catch { queue.finish() }
        }
        var transport: (any P2PDataChannelTransport)?
        var relay: Task<Void, Never>?
        defer {
            queue.finish()
            signals.cancel()
            relay?.cancel()
            catalogTransport = nil
            moves.removeAll()
            transport?.close()
            stop()
        }
        var candidates: [(String, String?)] = []
        var offered = false
        var opened = false
        var reader = CatalogReader(expectedSpaceId: spaceId)
        var delivered: UInt64?
        var latest: Snapshot?
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var refreshing = true
        var wanted: UInt64 = 0
        var retries = 0
        do {
            for await input in events {
                try Task.checkCancellation()
                switch input {
                case .guest(.checking): await onEvent(.checking)
                case .guest(.waitingForApproval): await onEvent(.waitingForApproval)
                case .guest(.admitted(let admission)):
                    let peer = try P2PDefaultTransport.makeSpaceTransport(iceServers: admission.iceServers)
                    transport = peer
                    armTimeout(seconds: 30)
                    relay = Task {
                        for await event in peer.events {
                            guard case .enqueued = queue.yield(.channel(event)) else { break }
                        }
                        queue.finish()
                    }
                    await onEvent(.admitted(admission))
                case .guest(.ended(let code)):
                    await onEvent(.ended(code))
                    return
                case .guest(.offer(let sdp)):
                    guard let transport, !offered, !sdp.lowercased().contains(" typ relay") else {
                        throw Failure.invalidMessage
                    }
                    try transport.setRemoteDescription(sdp: sdp, type: "offer")
                    offered = true
                    for (candidate, mid) in candidates {
                        try transport.addRemoteCandidate(candidate: candidate, sdpMid: mid)
                    }
                    candidates.removeAll()
                case .guest(.ice(let candidate, let mid, _)):
                    guard let transport, !candidate.isEmpty, !candidate.lowercased().contains(" typ relay") else { continue }
                    if offered {
                        try transport.addRemoteCandidate(candidate: candidate, sdpMid: mid)
                    } else {
                        guard candidates.count < 64 else { throw Failure.invalidMessage }
                        candidates.append((candidate, mid))
                    }
                case .channel(.localDescription(let sdp, let type)):
                    guard type == "answer" else { throw Failure.invalidMessage }
                    try await answer(sdp: sdp)
                case .channel(.localCandidate(let candidate, let mid)):
                    try await sendIce(candidate: candidate, sdpMid: mid, sdpMLineIndex: 0)
                case .channel(.dataChannelOpen):
                    guard let transport, offered, !opened else { throw Failure.invalidMessage }
                    opened = true
                    catalogTransport = transport
                    try transport.send(CatalogReader.firstRequest)
                case .channel(.dataChannelMessage(let data)):
                    guard let transport, opened, stopped == nil else { throw Failure.invalidMessage }
                    if data.count <= 512, let response = try? decoder.decode([String: String].self, from: data),
                       response["type"] == "SPACE_MOVE_RESULT" {
                        guard let id = response["id"], moves.remove(id) != nil, let status = response["status"],
                              ["applied", "duplicate", "conflict", "denied"].contains(status) else {
                            throw Failure.invalidMessage
                        }
                        await onEvent(.moveResult(id: id, status: status))
                        continue
                    }
                    if data.count <= 65536, let change = try? decoder.decode(Change.self, from: data),
                       change.type == "SPACE_CATALOG_CHANGED", let revision = UInt64(change.revision), String(revision) == change.revision {
                        wanted = max(wanted, revision)
                        if !refreshing, let previous = latest, revision > 0, revision - 1 == previous.revision,
                           change.base == String(previous.revision), let item = change.replacement,
                           let index = previous.items.firstIndex(where: { $0.itemId == item.itemId }),
                           item.canReplace(previous.items[index], generation: previous.accessGeneration) {
                            var items = previous.items
                            items[index] = item
                            let snapshot = Snapshot(revision: revision, title: previous.title,
                                preferredView: previous.preferredView, pageCount: 0, items: items,
                                zones: previous.zones, accessGeneration: previous.accessGeneration)
                            delivered = revision
                            latest = snapshot
                            await onEvent(.snapshot(snapshot))
                            continue
                        }
                        if !refreshing, let delivered, wanted > delivered {
                            reader = CatalogReader(expectedSpaceId: spaceId)
                            refreshing = true
                            armTimeout(seconds: 30)
                            try transport.send(CatalogReader.firstRequest)
                        }
                        continue
                    }
                    guard refreshing else { throw Failure.invalidMessage }
                    do {
                        switch try reader.append(data) {
                        case .request(let request): try transport.send(request)
                        case .complete(let snapshot):
                            guard snapshot.revision >= max(wanted, delivered ?? 0) else { throw Failure.invalidMessage }
                            if let latest {
                                guard (latest.accessGeneration == nil) == (snapshot.accessGeneration == nil),
                                      (snapshot.accessGeneration ?? 0) >= (latest.accessGeneration ?? 0) else {
                                    throw Failure.invalidMessage
                                }
                            }
                            latest = snapshot
                            delivered = snapshot.revision
                            refreshing = false
                            retries = 0
                            timeout?.cancel()
                            await onEvent(.snapshot(snapshot))
                        }
                    } catch {
                        // Keep the previous complete snapshot visible while recovering a malformed page.
                        guard retries < 3, stopped == nil, transport.isOpen else { throw Failure.invalidMessage }
                        retries += 1
                        reader = CatalogReader(expectedSpaceId: spaceId)
                        try transport.send(CatalogReader.firstRequest)
                    }
                case .channel(.error), .channel(.dataChannelClosed), .channel(.connectionStateChanged(.failed)):
                    throw Failure.invalidMessage
                default: break
                }
            }
            try Task.checkCancellation()
            throw Failure.invalidMessage
        } catch {
            end(Task.isCancelled ? "CANCELLED" : "CHANNEL_FAILED")
            await onEvent(.ended(stopped ?? "CHANNEL_FAILED"))
            throw error
        }
    }
}
