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
    private let identity: SharedSpaceDeviceIdentity
    private let rememberDevice: Bool
    private let resumeMode: Bool
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private var started = false
    private var stopped: String?
    private var timeout: Task<Void, Never>?
    private var organizer: String?
    private var organizerPublicKey: String?
    private var transferHandler: (@Sendable (SpaceTransferControl) -> Void)?
    private var transferSubscribed = false
    private var directSubscribed = false
    private var directIceServers: [String] = []
    private var directReadyHandler: (@Sendable (String) -> Void)?
    private let directReplay = SharedSpaceGrantReplayGuard()
    private var downloads: [String: SpaceFileDownload] = [:]
    private var transfers: [String: TransferSlot] = [:]
    // Prevent delayed duplicates of cancelled inbound grants from reopening a slot.
    private var retiredTransfers: [String: Int64] = [:]
    private var challenge: String?
    private var catalogTransport: (any P2PDataChannelTransport)?
    private var cursorHandler: (@Sendable (String, SpaceCursor.Frame?) -> Void)?
    private var cursorStream: Task<Void, Never>?
    private var cursorTimer: Task<Void, Never>?
    private var cursorDeadline: UInt64?
    private var cursorSender = SpaceCursor.Publisher()
    private var cursorReceiver = SpaceCursor.Receiver()
    private var cursorGeneration: UInt64?
    private var dragHandler: (@Sendable (DragEvent) -> Void)?
    private var dragSubscribed = false
    private var zoneDragSubscribed = false
    private var highestDragToken: UInt64 = 0
    private var drags = [String: ActiveDrag]()
    private var moves = Set<String>()
    private var moveTimers = [String: Task<Void, Never>]()
    private var expiredMoves = Set<String>()
    private var guestRole: SpaceRole?
    private var activeReader: CatalogReader?
    private var latestSnapshot: Snapshot?
    private var latestRevision: UInt64?
    private var catalogRefreshing = true
    private var catalogEpoch: UInt64 = 0
    private var zoneSigning = false
    private var pendingZone: PendingZone?
    private var activeSyncFallbackSeconds: Double = 0.05
    private var fileStatusHandler: (@Sendable (SpaceFileStatusEvent) -> Void)?
    private var fileStatusStore: SpaceFileStatus.ClientStore
    private var fileStatusSubscribed = false
    private var fileStatusGeneration: UInt64?
    private var fileStatusCheckSessionId: String?
    private var fileStatusResyncRetries = 0
    private var localBindingsStore: SharedSpaceStore?
    private var cachedBindingsByItem: [String: SpaceLocalFileBinding] = [:]
    private var localBindingsLoaded = false
    private var localFileSource: any SpaceLocalFileSource = SystemSpaceLocalFileSource()
    private var ownerCheckSeqByItem: [String: UInt64] = [:]
    private var ownerCheckEpochByItem: [String: UInt64] = [:]
    private var ownerInFlightItems: Set<String> = []
    private var ownerCheckTasks: [UUID: Task<Void, Never>] = [:]
    #if DEBUG
    private var debugTransportWrapper: (@Sendable (any P2PDataChannelTransport) -> any P2PDataChannelTransport)?
    private var debugForceLegacyDragSubscription = false
    private var debugDisableFileStatusSubscription = false
    private var debugForceCatalogV1 = false
    func setDebugTransportWrapper(_ wrapper: @escaping @Sendable (any P2PDataChannelTransport) -> any P2PDataChannelTransport) {
        debugTransportWrapper = wrapper
    }
    func setDebugForceLegacyDragSubscription(_ enabled: Bool) {
        debugForceLegacyDragSubscription = enabled
    }
    func setDebugDisableFileStatusSubscription(_ enabled: Bool) {
        debugDisableFileStatusSubscription = enabled
    }
    func setDebugForceCatalogV1(_ enabled: Bool) {
        debugForceCatalogV1 = enabled
    }
    #endif

    init(
        link: SharedSpaceInviteLink,
        name: String,
        pin: String,
        identity: SharedSpaceDeviceIdentity = SharedSpaceDeviceIdentity(),
        rememberDevice: Bool = false
    ) throws {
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
        self.identity = identity
        self.rememberDevice = rememberDevice
        self.resumeMode = false
        self.fileStatusStore = SpaceFileStatus.ClientStore(expectedSpaceId: link.spaceId)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration, delegate: GuestSocketPolicy(), delegateQueue: nil)
        socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 128 * 1024
    }

    init(
        originURL: URL,
        spaceId: String,
        name: String,
        identity: SharedSpaceDeviceIdentity
    ) throws {
        try SharedSpaceValidator.validateIdentifier(spaceId, field: "space_id")
        let allowed = originURL.scheme == "https" && (originURL.port == nil || originURL.port == 443) &&
            [P2PShareConstants.productionHost, P2PShareConstants.legacyHost].contains(originURL.host ?? "")
        let loopback = SharedSpaceInviteLink.defaultAllowLoopback && originURL.scheme == "http" &&
            ["127.0.0.1", "localhost", "[::1]"].contains(originURL.host ?? "")
        guard allowed || loopback, originURL.user == nil, originURL.password == nil,
              var endpoint = URLComponents(url: originURL, resolvingAgainstBaseURL: false),
              endpoint.query == nil, endpoint.fragment == nil else { throw Failure.invalidLink }
        endpoint.scheme = loopback ? "ws" : "wss"
        endpoint.path = "/ws/v1/spaces"
        guard let url = endpoint.url else { throw Failure.invalidLink }
        self.name = try SharedSpaceValidator.validateDeviceName(name)
        self.spaceId = spaceId
        self.inviteId = "resume"
        self.credentials = nil
        self.identity = identity
        self.rememberDevice = true
        self.resumeMode = true
        self.fileStatusStore = SpaceFileStatus.ClientStore(expectedSpaceId: spaceId)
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
        organizerPublicKey = nil
        resetFileStatusState(reason: Self.mapEndReasonToAvailabilityReason(reason))
        resetZoneState()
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
        guard nonce.utf8.count == 64,
              nonce.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure.invalidMessage
        }
        if resumeMode {
            let text = "dd-space-device-v1:resume:\(spaceId):resume:\(nonce):\(identity.deviceId):\(identity.publicKeyB64)"
            let signature = try identity.sign(data: Data(text.utf8))
            try await send(["type": "SPACE_JOIN", "spaceId": spaceId, "inviteId": "resume",
                            "deviceId": identity.deviceId, "publicKeyB64": identity.publicKeyB64,
                            "displayName": name, "isGuest": false,
                            "membership": "resume", "signature": signature])
            return
        }
        guard let credentials else { throw Failure.invalidMessage }
        self.credentials = nil
        let aad = "dd-space-pin-v1:\(spaceId):\(inviteId):\(nonce):\(identity.deviceId):\(identity.publicKeyB64)"
        let box = try AES.GCM.seal(credentials.pin, using: credentials.secret, authenticating: Data(aad.utf8))
        guard let proof = box.combined else { throw Failure.invalidMessage }
        var message: [String: Any] = ["type": "SPACE_JOIN", "spaceId": spaceId, "inviteId": inviteId,
                                      "deviceId": identity.deviceId, "publicKeyB64": identity.publicKeyB64,
                                      "displayName": name, "isGuest": !rememberDevice,
                                      "proof": P2PCrypto.base64UrlEncode(proof)]
        if rememberDevice {
            let text = "dd-space-device-v1:enroll:\(spaceId):\(inviteId):\(nonce):\(identity.deviceId):\(identity.publicKeyB64)"
            message["membership"] = "enroll"
            message["signature"] = try identity.sign(data: Data(text.utf8))
        }
        try await send(message)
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
                    organizerPublicKey = key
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

        fileprivate func withPosition(boardX: Double, boardY: Double) -> Self {
            Self(
                itemId: itemId, authorDeviceId: authorDeviceId, title: title, kind: kind,
                noteText: noteText, linkUrl: linkUrl, ownerDisplayName: ownerDisplayName,
                availability: availability, itemRevision: itemRevision,
                accessGeneration: accessGeneration, zoneId: zoneId, deleted: deleted,
                fileSizeBytes: fileSizeBytes, boardX: boardX, boardY: boardY,
                boardWidth: boardWidth, boardHeight: boardHeight, boardZIndex: boardZIndex
            )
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
        let supportsZoneCommands: Bool
        let supportsCursors: Bool
        let supportsDrag: Bool
        let supportsZoneDrag: Bool
        let supportsFileStatus: Bool
        let supportsTransferControl: Bool
        let supportsDirectLink: Bool

        init(
            revision: UInt64,
            title: String,
            preferredView: SpaceViewMode,
            pageCount: Int,
            items: [CatalogItem],
            zones: [CatalogZone],
            accessGeneration: UInt64?,
            supportsZoneCommands: Bool = false, supportsCursors: Bool = false,
            supportsDrag: Bool = false, supportsZoneDrag: Bool = false,
            supportsFileStatus: Bool = false, supportsTransferControl: Bool = false,
            supportsDirectLink: Bool = false
        ) {
            self.revision = revision
            self.title = title
            self.preferredView = preferredView
            self.pageCount = pageCount
            self.items = items
            self.zones = zones
            self.accessGeneration = accessGeneration
            self.supportsZoneCommands = supportsZoneCommands
            self.supportsCursors = supportsCursors
            self.supportsDrag = supportsDrag
            self.supportsZoneDrag = supportsZoneDrag
            self.supportsFileStatus = supportsFileStatus
            self.supportsTransferControl = supportsTransferControl && supportsFileStatus
            self.supportsDirectLink = supportsDirectLink && self.supportsTransferControl
        }
    }

    enum CatalogEvent: Sendable {
        case checking, waitingForApproval
        case admitted(Admission)
        case snapshot(Snapshot)
        case moveResult(id: String, status: String)
        case zoneResult(id: String, status: String, revision: UInt64?)
        case ended(String)
    }

    /// Tolerant decoder for optional `zone_commands_version`.
    /// Checks `Bool` before `Int` so Darwin JSONDecoder cannot bridge `true` to `1`,
    /// and ignores invalid types (strings, floats, null, objects) without failing page decode.
    private struct OptionalZoneCommandsVersion: Decodable {
        let isV1: Bool
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if (try? container.decode(Bool.self)) != nil {
                isV1 = false
            } else if let number = try? container.decode(Int.self) {
                isV1 = (number == 1)
            } else {
                isV1 = false
            }
        }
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
        let zoneCommandsVersion: OptionalZoneCommandsVersion?
        let cursorVersion: OptionalZoneCommandsVersion?
        let dragVersion: OptionalZoneCommandsVersion?
        let zoneDragVersion: OptionalZoneCommandsVersion?
        let fileStatusVersion: OptionalZoneCommandsVersion?
        let transferControlVersion: OptionalZoneCommandsVersion?
        let directLinkVersion: OptionalZoneCommandsVersion?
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
        private var draftZoneCommands = false
        private var draftCursors = false
        private var draftDrag = false
        private var draftZoneDrag = false
        private var draftFileStatus = false
        private var draftTransferControl = false
        private var draftDirectLink = false
        private var ids = Set<String>()
        private var zoneIds = Set<String>()
        private var items = [CatalogItem]()
        private var zones = [CatalogZone]()
        private var finished = false

        init(expectedSpaceId: String? = nil) { self.expectedSpaceId = expectedSpaceId }
        static let firstRequest = Data(#"{"type":"SPACE_SYNC_REQUEST","catalog_version":2}"#.utf8)
        static let firstRequestV1 = Data(#"{"type":"SPACE_SYNC_REQUEST"}"#.utf8)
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
                    draftZoneCommands = false
                    draftCursors = false
                    draftDrag = false
                    draftZoneDrag = false
                    draftFileStatus = false
                    draftTransferControl = false
                    draftDirectLink = false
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
            if frame.offset == 0 {
                draftCursors = true
                draftDrag = true
                draftZoneDrag = true
                draftFileStatus = true
                draftTransferControl = true
                draftDirectLink = true
                draftZoneCommands = (frame.catalogVersion == 2) && (frame.zoneCommandsVersion?.isV1 == true)
            }
            draftCursors = draftCursors && frame.catalogVersion == 2 && frame.cursorVersion?.isV1 == true
            draftDrag = draftDrag && draftCursors && frame.dragVersion?.isV1 == true
            draftFileStatus = draftFileStatus && frame.catalogVersion == 2 && frame.fileStatusVersion?.isV1 == true
            draftTransferControl = draftTransferControl && draftFileStatus && frame.transferControlVersion?.isV1 == true
            draftDirectLink = draftDirectLink && draftTransferControl && frame.directLinkVersion?.isV1 == true
            if frame.catalogVersion != 2 || frame.zoneCommandsVersion?.isV1 != true {
                draftZoneCommands = false
            }
            draftZoneDrag = draftZoneDrag && draftCursors && draftDrag && draftZoneCommands && frame.zoneDragVersion?.isV1 == true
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
                                      items: items, zones: zones, accessGeneration: access,
                                      supportsZoneCommands: draftZoneCommands, supportsCursors: draftCursors,
                                      supportsDrag: draftDrag, supportsZoneDrag: draftZoneDrag,
                                      supportsFileStatus: draftFileStatus, supportsTransferControl: draftTransferControl,
                                      supportsDirectLink: draftDirectLink))
        }
    }

    struct PreparedZoneCommand: Sendable {
        let id: String
        let frame: Data
        let spaceId: String
        let deviceId: String
        let publicKeyB64: String
        let accessGeneration: UInt64
    }

    enum ZoneCommandStatus: String, Sendable {
        case applied, duplicate, conflict, denied
    }

    struct ZoneCommandOutcome: Sendable {
        let id: String
        let status: String
        let revision: UInt64?
        let prepared: PreparedZoneCommand
        let synced: Bool
    }

    enum ZoneCommandInput: Sendable {
        case createZone(zoneId: String, title: String, boardPosition: SpaceBoardPosition)
        case renameZone(zoneId: String, title: String)
        case moveZone(zoneId: String, worldOrigin: SpaceCanvasPoint)
        case dissolveZone(zoneId: String)
        case putItemInZone(itemId: String, targetZoneId: String, targetWorldOrigin: SpaceCanvasPoint?)
        case transferItemZone(itemId: String, sourceZoneId: String, targetZoneId: String, targetWorldOrigin: SpaceCanvasPoint?)
        case extractItemFromZone(itemId: String, sourceZoneId: String, targetWorldOrigin: SpaceCanvasPoint?)
        case moveCanvasItem(itemId: String, targetWorldOrigin: SpaceCanvasPoint)
    }

    private final class PendingZone: @unchecked Sendable {
        let id: String
        let prepared: PreparedZoneCommand
        let epoch: UInt64
        var ack: (status: ZoneCommandStatus, revision: UInt64?)?
        var ackTimer: Task<Void, Never>?
        var syncTimer: Task<Void, Never>?
        var continuation: CheckedContinuation<ZoneCommandOutcome, Never>?

        init(id: String, prepared: PreparedZoneCommand, epoch: UInt64) {
            self.id = id
            self.prepared = prepared
            self.epoch = epoch
        }
    }

    func setCursorHandler(_ handler: (@Sendable (String, SpaceCursor.Frame?) -> Void)?) {
        cursorHandler = handler
    }

    struct DragEvent: Sendable {
        let status: String
        let target: SpaceDrag.Target
        let peerID: String
        let token: String
        let point: SpaceCursor.Point?

        var itemID: String { target.id }
        var targetKind: String { target.kindName }
        var zoneID: String? { target.parentZoneID }

        init(status: String, target: SpaceDrag.Target, peerID: String, token: String, point: SpaceCursor.Point?) {
            self.status = status
            self.target = target
            self.peerID = peerID
            self.token = token
            self.point = point
        }

        init(status: String, itemID: String, peerID: String, token: String, point: SpaceCursor.Point?) {
            self.init(status: status, target: .card(itemID, parent: nil), peerID: peerID, token: token, point: point)
        }
    }

    private struct ActiveDrag {
        let target: SpaceDrag.Target
        let peerID: String
        var received: UInt64 = 0
        var sent: UInt64 = 0
        var nextSend: UInt64 = 0
        var preview: SpaceCursor.Point?
    }

    func setDragHandler(_ handler: (@Sendable (DragEvent) -> Void)?) {
        dragHandler = handler
    }

    private static func dragCounter(_ raw: String) -> UInt64? {
        SpaceDrag.parseCounter(raw)
    }

    private func clearDrags() {
        dragSubscribed = false
        zoneDragSubscribed = false
        let previous = drags
        drags.removeAll()
        for (token, drag) in previous {
            dragHandler?(DragEvent(status: "released", target: drag.target, peerID: drag.peerID,
                                   token: token, point: nil))
        }
    }

    private func configureDrags(_ snapshot: Snapshot) {
        guard snapshot.supportsDrag, cursorGeneration != nil,
              let transport = catalogTransport, transport.isOpen else { clearDrags(); return }
        #if DEBUG
        let wantZoneDrag = snapshot.supportsZoneDrag && !debugForceLegacyDragSubscription
        #else
        let wantZoneDrag = snapshot.supportsZoneDrag
        #endif
        if dragSubscribed && zoneDragSubscribed != wantZoneDrag {
            clearDrags()
        }
        guard !dragSubscribed else { return }
        guard let bytes = SpaceDrag.SubscribeRequest(zoneDragVersion: wantZoneDrag ? 1 : nil).encoded() else {
            clearDrags()
            return
        }
        do {
            try transport.send(bytes)
            dragSubscribed = true
            zoneDragSubscribed = wantZoneDrag
        } catch { clearDrags() }
    }

    func beginDrag(_ item: CatalogItem) throws {
        guard dragSubscribed, guestRole == .member, !catalogRefreshing,
              let revision = item.itemRevision,
              let transport = catalogTransport, transport.isOpen
        else { throw Failure.invalidMessage }
        let request: SpaceDrag.BeginRequest
        if let zoneID = item.zoneId {
            guard zoneDragSubscribed,
                  let zone = latestSnapshot?.zones.first(where: { $0.zoneId == zoneID }),
                  let bytes = SpaceDrag.BeginRequest(
                      target: .card(item.itemId, parent: zone.zoneId),
                      revision: revision,
                      parentRevision: zone.revision
                  ).encoded() else { throw Failure.invalidMessage }
            try transport.send(bytes)
            return
        }
        request = SpaceDrag.BeginRequest(target: .card(item.itemId, parent: nil), revision: revision, parentRevision: nil)
        guard let bytes = request.encoded() else { throw Failure.invalidMessage }
        try transport.send(bytes)
    }

    func beginZoneDrag(_ zone: CatalogZone) throws {
        guard dragSubscribed, zoneDragSubscribed, guestRole == .member, !catalogRefreshing,
              let transport = catalogTransport, transport.isOpen,
              let bytes = SpaceDrag.BeginRequest(target: .zone(zone.zoneId), revision: zone.revision, parentRevision: nil).encoded()
        else { throw Failure.invalidMessage }
        try transport.send(bytes)
    }

    func cancelDrag(token: String) throws {
        guard dragSubscribed, let parsed = Self.dragCounter(token),
              drags[token]?.peerID == identity.deviceId,
              let transport = catalogTransport, transport.isOpen,
              let bytes = SpaceDrag.CancelRequest(token: parsed).encoded() else { throw Failure.invalidMessage }
        try transport.send(bytes)
    }

    @discardableResult
    func previewDrag(token: String, point: SpaceCursor.Point) -> Bool {
        let now = SpaceCursor.now
        guard dragSubscribed, point.valid, canPublishCursor(),
              let parsedToken = Self.dragCounter(token),
              var drag = drags[token], drag.peerID == identity.deviceId,
              now >= drag.nextSend, drag.sent < SpaceCursor.maxCounter,
              let transport = catalogTransport as? any SpaceCursorTransport else { return false }
        let nextSeq = drag.sent + 1
        guard let data = SpaceDrag.PreviewFrame(token: parsedToken, sequence: nextSeq, point: point).encoded() else {
            return false
        }
        guard transport.sendCursor(data) else { return false }
        drag.sent = nextSeq
        drag.nextSend = now + SpaceCursor.interval
        drag.preview = point
        drags[token] = drag
        return true
    }

    /// Read-only display position for a zone: active preview origin if any, else confirmed catalog origin.
    func displayPosition(forZone zoneId: String) -> SpaceCursor.Point? {
        guard let zone = latestSnapshot?.zones.first(where: { $0.zoneId == zoneId }) else { return nil }
        if let active = drags.values.first(where: { $0.target == .zone(zoneId) }),
           let preview = active.preview {
            return preview
        }
        return SpaceCursor.Point(x: zone.boardX, y: zone.boardY)
    }

    /// Read-only display position for a card: its own active preview, or derived from its parent zone's
    /// confirmed + preview positions (zero accumulated drift), else confirmed catalog position.
    func displayPosition(forItem itemId: String) -> SpaceCursor.Point? {
        guard let snapshot = latestSnapshot,
              let item = snapshot.items.first(where: { $0.itemId == itemId }),
              let x = item.boardX, let y = item.boardY else { return nil }
        let confirmed = SpaceCursor.Point(x: x, y: y)
        if let active = drags.values.first(where: { $0.target == .card(itemId, parent: item.zoneId) }),
           let preview = active.preview {
            return preview
        }
        if let zoneID = item.zoneId,
           let zone = snapshot.zones.first(where: { $0.zoneId == zoneID }),
           let zoneDrag = drags.values.first(where: { $0.target == .zone(zoneID) }),
           let previewZone = zoneDrag.preview {
            return SpaceDrag.childDisplayPosition(
                confirmedChild: confirmed,
                confirmedZone: SpaceCursor.Point(x: zone.boardX, y: zone.boardY),
                previewZone: previewZone
            )
        }
        return confirmed
    }

    private func receiveDragEvent(_ fields: [String: Any]) {
        guard dragSubscribed,
              let frame = SpaceDrag.EventFrame.decode(fields, allowExtended: zoneDragSubscribed) else { return }
        let token = String(frame.token)
        switch frame.status {
        case "granted":
            guard frame.token > highestDragToken, drags[token] == nil, drags.count < 32,
                  !drags.values.contains(where: { $0.target.overlaps(frame.target) }) else { return }
            highestDragToken = frame.token
            drags[token] = ActiveDrag(target: frame.target, peerID: frame.peerID)
        case "released":
            guard let drag = drags[token], drag.target == frame.target, drag.peerID == frame.peerID else { return }
            drags.removeValue(forKey: token)
        case "denied":
            guard frame.token == 0, frame.peerID == identity.deviceId else { return }
        default: return
        }
        dragHandler?(DragEvent(status: frame.status, target: frame.target, peerID: frame.peerID,
                               token: token, point: nil))
    }

    private func receiveDragPreview(_ data: Data) {
        guard let frame = SpaceDrag.PreviewFrame.decode(data) else { return }
        let token = String(frame.token)
        guard var drag = drags[token], drag.peerID != identity.deviceId,
              frame.sequence > drag.received else { return }
        drag.received = frame.sequence
        drag.preview = frame.point
        drags[token] = drag
        dragHandler?(DragEvent(status: "preview", target: drag.target, peerID: drag.peerID,
                               token: token, point: frame.point))
    }

    private func clearCursors() {
        clearDrags()
        cursorTimer?.cancel()
        cursorTimer = nil
        cursorDeadline = nil
        cursorGeneration = nil
        // The same DCEP channel survives a generation refresh. Keep counter and
        // replay protection until the entire transport ends.
        cursorSender.discardPending()
        for peer in cursorReceiver.expire(at: UInt64.max) { cursorHandler?(peer, nil) }
    }

    private func configureCursors(_ snapshot: Snapshot) {
        guard let transport = catalogTransport as? any SpaceCursorTransport,
              let generation = snapshot.accessGeneration, snapshot.supportsCursors,
              stopped == nil else { clearCursors(); return }
        if cursorGeneration != generation {
            clearCursors()
            cursorGeneration = generation
        }
        guard cursorStream == nil else { return }
        do { try transport.enableCursorChannel(initiator: true) }
        catch { clearCursors(); return }
        cursorStream = Task { [weak self] in
            for await data in transport.cursorMessages {
                guard !Task.isCancelled, let self else { return }
                await self.receiveCursor(data)
            }
            await self?.cursorStreamEnded()
        }
    }

    private func cursorStreamEnded() {
        // A later catalog refresh must re-check the transport before subscribing.
        cursorStream = nil
        clearCursors()
    }

    private func receiveCursor(_ data: Data) {
        if !drags.isEmpty, data.count <= SpaceCursor.maxBytes,
           let fields = try? JSONDecoder().decode([String: String].self, from: data),
           fields["type"] == "SPACE_DRAG_PREVIEW" {
            receiveDragPreview(data)
            return
        }
        guard stopped == nil, cursorGeneration != nil,
              let frame = cursorReceiver.receive(data, selfID: identity.deviceId, at: SpaceCursor.now),
              let author = frame.identity else { return }
        cursorHandler?(author.peerID, frame.point == nil ? nil : frame)
        scheduleCursorTimer()
    }

    func canPublishCursor() -> Bool {
        stopped == nil && guestRole == .member && cursorGeneration != nil &&
            (catalogTransport as? any SpaceCursorTransport)?.cursorOpen == true
    }

    @discardableResult
    func publishCursor(_ point: SpaceCursor.Point?) -> Bool {
        guard point?.valid != false, canPublishCursor() else { return false }
        cursorSender.offer(point, at: SpaceCursor.now)
        return flushCursors()
    }

    @discardableResult
    private func flushCursors() -> Bool {
        let time = SpaceCursor.now
        for peer in cursorReceiver.expire(at: time) { cursorHandler?(peer, nil) }
        defer { scheduleCursorTimer() }
        guard let frame = cursorSender.take(at: time) else { return true }
        guard canPublishCursor(), let data = frame.encoded(),
              let transport = catalogTransport as? any SpaceCursorTransport else { return false }
        return transport.sendCursor(data)
    }

    private func scheduleCursorTimer() {
        let deadline = [cursorSender.nextDeadline, cursorReceiver.nextDeadline].compactMap { $0 }.min()
        guard deadline != cursorDeadline else { return }
        cursorTimer?.cancel()
        cursorDeadline = deadline
        guard let deadline else { cursorTimer = nil; return }
        let time = SpaceCursor.now
        cursorTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(deadline > time ? deadline - time : 0)) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            await self.cursorTimerFired()
        }
    }

    private func cursorTimerFired() {
        cursorDeadline = nil
        flushCursors()
    }

    private func resetZoneState() {
        resetFileStatusState(reason: .organizerOffline)
        cursorStream?.cancel()
        cursorStream = nil
        clearCursors()
        cursorSender = SpaceCursor.Publisher()
        cursorReceiver = SpaceCursor.Receiver()
        cursorHandler = nil
        dragHandler = nil
        highestDragToken = 0
        catalogEpoch &+= 1
        catalogRefreshing = true
        latestSnapshot = nil
        latestRevision = nil
        guestRole = nil
        activeReader = nil
        for task in moveTimers.values { task.cancel() }
        moveTimers.removeAll()
        moves.removeAll()
        expiredMoves.removeAll()
        if let pending = pendingZone {
            pending.ackTimer?.cancel()
            pending.syncTimer?.cancel()
            pendingZone = nil
            pending.continuation?.resume(returning: ZoneCommandOutcome(
                id: pending.id,
                status: pending.ack?.status.rawValue ?? "unknown",
                revision: pending.ack?.revision,
                prepared: pending.prepared,
                synced: false
            ))
            pending.continuation = nil
        }
    }

    private func settlePendingZone(_ entry: PendingZone, outcome: ZoneCommandOutcome) {
        guard pendingZone === entry else { return }
        entry.ackTimer?.cancel()
        entry.syncTimer?.cancel()
        pendingZone = nil
        let cont = entry.continuation
        entry.continuation = nil
        cont?.resume(returning: outcome)
    }

    private func triggerCatalogRefresh() {
        guard let transport = catalogTransport, stopped == nil, transport.isOpen else { return }
        guard !catalogRefreshing else { return }
        activeReader = CatalogReader(expectedSpaceId: spaceId)
        catalogRefreshing = true
        armTimeout(seconds: 30)
        try? transport.send(CatalogReader.firstRequest)
    }

    private static func isNonBlankIdentifier(_ raw: String) -> Bool {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return (try? SharedSpaceValidator.validateIdentifier(raw, field: "id")) != nil
    }

    private static func parseZoneResult(data: Data, object: [String: Any]) -> (id: String, status: ZoneCommandStatus, revision: UInt64?)? {
        guard data.count <= 512,
              let id = object["id"] as? String, isNonBlankIdentifier(id),
              let statusRaw = object["status"] as? String,
              let status = ZoneCommandStatus(rawValue: statusRaw) else {
            return nil
        }
        if status == .denied {
            guard !object.keys.contains("revision") else { return nil }
            return (id, .denied, nil)
        }
        guard let rawRev = object["revision"] as? String,
              let rev = UInt64(rawRev), String(rev) == rawRev else {
            return nil
        }
        return (id, status, rev)
    }

    private static func findUniqueZone(_ zones: [CatalogZone], id: String) throws -> (zoneId: String, revision: UInt64) {
        guard isNonBlankIdentifier(id) else { throw Failure.invalidMessage }
        let matches = zones.filter { $0.zoneId == id }
        guard matches.count == 1, let zone = matches.first,
              let rev = UInt64(zone.revision), rev > 0, String(rev) == zone.revision else {
            throw Failure.invalidMessage
        }
        return (zone.zoneId, rev)
    }

    private static func findUniqueItem(_ items: [CatalogItem], id: String, generation: UInt64) throws -> (itemId: String, revision: UInt64, zoneId: String?) {
        try SharedSpaceValidator.validateIdentifier(id, field: "item_id")
        let matches = items.filter { $0.itemId == id }
        guard matches.count == 1, let item = matches.first,
              item.deleted != true,
              let rawRev = item.itemRevision, let rev = UInt64(rawRev), String(rev) == rawRev,
              item.accessGeneration == String(generation),
              let bx = item.boardX, let by = item.boardY, let bw = item.boardWidth,
              let bh = item.boardHeight, let bz = item.boardZIndex,
              SpaceBoardPosition(x: bx, y: by, width: bw, height: bh, zIndex: bz).isValidCanvasFrame else {
            throw Failure.invalidMessage
        }
        if let z = item.zoneId, !isNonBlankIdentifier(z) {
            throw Failure.invalidMessage
        }
        return (item.itemId, rev, item.zoneId)
    }

    private static func buildZoneCommandKind(_ input: ZoneCommandInput, snapshot: Snapshot) throws -> SpaceZoneCommandKind {
        guard let generation = snapshot.accessGeneration else { throw Failure.invalidMessage }
        switch input {
        case .createZone(let zoneId, let title, let boardPosition):
            guard isNonBlankIdentifier(zoneId),
                  !snapshot.zones.contains(where: { $0.zoneId == zoneId }),
                  boardPosition.isValidCanvasFrame else { throw Failure.invalidMessage }
            let cleanTitle = try SharedSpaceValidator.validateTitle(title)
            return .createZone(zoneId: zoneId, title: cleanTitle, boardPosition: boardPosition)
        case .renameZone(let zoneId, let title):
            let zone = try findUniqueZone(snapshot.zones, id: zoneId)
            let cleanTitle = try SharedSpaceValidator.validateTitle(title)
            return .renameZone(zoneId: zone.zoneId, baseZoneRevision: zone.revision, title: cleanTitle)
        case .moveZone(let zoneId, let worldOrigin):
            let zone = try findUniqueZone(snapshot.zones, id: zoneId)
            guard worldOrigin.x.isFinite, worldOrigin.y.isFinite else { throw Failure.invalidMessage }
            return .moveZone(zoneId: zone.zoneId, baseZoneRevision: zone.revision, worldOrigin: worldOrigin)
        case .dissolveZone(let zoneId):
            let zone = try findUniqueZone(snapshot.zones, id: zoneId)
            return .dissolveZone(zoneId: zone.zoneId, baseZoneRevision: zone.revision)
        case .putItemInZone(let itemId, let targetZoneId, let targetWorldOrigin):
            let item = try findUniqueItem(snapshot.items, id: itemId, generation: generation)
            guard item.zoneId == nil else { throw Failure.invalidMessage }
            let target = try findUniqueZone(snapshot.zones, id: targetZoneId)
            if let origin = targetWorldOrigin, (!origin.x.isFinite || !origin.y.isFinite) { throw Failure.invalidMessage }
            return .putItemInZone(itemId: item.itemId, baseItemRevision: item.revision,
                                  targetZoneId: target.zoneId, baseTargetZoneRevision: target.revision,
                                  targetWorldOrigin: targetWorldOrigin)
        case .transferItemZone(let itemId, let sourceZoneId, let targetZoneId, let targetWorldOrigin):
            let item = try findUniqueItem(snapshot.items, id: itemId, generation: generation)
            guard sourceZoneId != targetZoneId, item.zoneId == sourceZoneId else { throw Failure.invalidMessage }
            let source = try findUniqueZone(snapshot.zones, id: sourceZoneId)
            let target = try findUniqueZone(snapshot.zones, id: targetZoneId)
            if let origin = targetWorldOrigin, (!origin.x.isFinite || !origin.y.isFinite) { throw Failure.invalidMessage }
            return .transferItemZone(itemId: item.itemId, baseItemRevision: item.revision,
                                     sourceZoneId: source.zoneId, baseSourceZoneRevision: source.revision,
                                     targetZoneId: target.zoneId, baseTargetZoneRevision: target.revision,
                                     targetWorldOrigin: targetWorldOrigin)
        case .extractItemFromZone(let itemId, let sourceZoneId, let targetWorldOrigin):
            let item = try findUniqueItem(snapshot.items, id: itemId, generation: generation)
            guard item.zoneId == sourceZoneId else { throw Failure.invalidMessage }
            let source = try findUniqueZone(snapshot.zones, id: sourceZoneId)
            if let origin = targetWorldOrigin, (!origin.x.isFinite || !origin.y.isFinite) { throw Failure.invalidMessage }
            return .extractItemFromZone(itemId: item.itemId, baseItemRevision: item.revision,
                                        sourceZoneId: source.zoneId, baseSourceZoneRevision: source.revision,
                                        targetWorldOrigin: targetWorldOrigin)
        case .moveCanvasItem(let itemId, let targetWorldOrigin):
            let item = try findUniqueItem(snapshot.items, id: itemId, generation: generation)
            guard targetWorldOrigin.x.isFinite, targetWorldOrigin.y.isFinite else { throw Failure.invalidMessage }
            var expectedZoneId: String?
            var baseZoneRev: UInt64?
            if let z = item.zoneId {
                let zone = try findUniqueZone(snapshot.zones, id: z)
                expectedZoneId = zone.zoneId
                baseZoneRev = zone.revision
            }
            return .moveCanvasItem(itemId: item.itemId, baseItemRevision: item.revision,
                                   expectedZoneId: expectedZoneId, baseZoneRevision: baseZoneRev,
                                   targetWorldOrigin: targetWorldOrigin)
        }
    }

    func canSendZoneCommands() -> Bool {
        guard stopped == nil, guestRole == .member, let transport = catalogTransport, transport.isOpen,
              !catalogRefreshing, !zoneSigning, pendingZone == nil, moves.isEmpty,
              let snapshot = latestSnapshot, snapshot.accessGeneration != nil,
              snapshot.supportsZoneCommands else {
            return false
        }
        return true
    }

    private func zoneFrameLimit(for transport: any P2PDataChannelTransport) -> Int {
        let negotiated = transport.negotiatedMaxMessageSize
        return negotiated > 0 ? min(4096, negotiated) : 4096
    }

    private func dispatchPreparedZone(
        _ prepared: PreparedZoneCommand,
        transport: any P2PDataChannelTransport,
        startEpoch: UInt64,
        timeoutSeconds: Double,
        syncFallbackSeconds: Double
    ) async throws -> ZoneCommandOutcome {
        guard stopped == nil, catalogEpoch == startEpoch, catalogTransport === transport, transport.isOpen,
              pendingZone == nil, !prepared.frame.isEmpty,
              prepared.frame.count <= zoneFrameLimit(for: transport) else {
            throw Failure.invalidMessage
        }
        let entry = PendingZone(id: prepared.id, prepared: prepared, epoch: startEpoch)
        pendingZone = entry
        do {
            try transport.send(prepared.frame)
        } catch {
            if pendingZone === entry { pendingZone = nil }
            throw error
        }
        return await withCheckedContinuation { continuation in
            entry.continuation = continuation
            entry.ackTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(timeoutSeconds)) } catch { return }
                await self?.handleZoneTimeout(entry)
            }
            entry.syncTimer = nil
            // Store fallback duration in a local capture inside handleZoneResult.
            _ = syncFallbackSeconds
        }
    }

    private func handleZoneTimeout(_ entry: PendingZone) {
        guard pendingZone === entry else { return }
        triggerCatalogRefresh()
        let synced: Bool
        if let rev = entry.ack?.revision, let latestRevision {
            synced = latestRevision >= rev
        } else {
            synced = false
        }
        settlePendingZone(entry, outcome: ZoneCommandOutcome(
            id: entry.id,
            status: entry.ack?.status.rawValue ?? "timeout",
            revision: entry.ack?.revision,
            prepared: entry.prepared,
            synced: synced
        ))
    }

    private func handleZoneSyncFallback(_ entry: PendingZone) {
        guard pendingZone === entry, let ack = entry.ack, let rev = ack.revision else { return }
        if let latestRevision, latestRevision >= rev { return }
        triggerCatalogRefresh()
    }

    private func handleZoneResult(_ result: (id: String, status: ZoneCommandStatus, revision: UInt64?), entry: PendingZone) {
        if result.status == .denied {
            settlePendingZone(entry, outcome: ZoneCommandOutcome(
                id: entry.id, status: "denied", revision: nil, prepared: entry.prepared, synced: true
            ))
            return
        }
        guard let rev = result.revision else { return }
        if result.status == .conflict {
            let synced = (latestRevision.map { $0 >= rev } ?? false)
            if !synced { triggerCatalogRefresh() }
            settlePendingZone(entry, outcome: ZoneCommandOutcome(
                id: entry.id, status: "conflict", revision: rev, prepared: entry.prepared, synced: synced
            ))
            return
        }
        if let latestRevision, latestRevision >= rev {
            settlePendingZone(entry, outcome: ZoneCommandOutcome(
                id: entry.id, status: result.status.rawValue, revision: rev, prepared: entry.prepared, synced: true
            ))
            return
        }
        entry.ack = (result.status, rev)
        if result.status == .duplicate {
            triggerCatalogRefresh()
        } else {
            let fallback = activeSyncFallbackSeconds
            entry.syncTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(fallback)) } catch { return }
                await self?.handleZoneSyncFallback(entry)
            }
        }
    }

    private func handleZoneCatalogPublished(_ revision: UInt64) {
        if let latest = latestRevision {
            latestRevision = max(latest, revision)
        } else {
            latestRevision = revision
        }
        guard let entry = pendingZone, let ack = entry.ack, let targetRev = ack.revision,
              let latest = latestRevision, latest >= targetRev else { return }
        settlePendingZone(entry, outcome: ZoneCommandOutcome(
            id: entry.id, status: ack.status.rawValue, revision: targetRev, prepared: entry.prepared, synced: true
        ))
    }

    /// Sign and send a canvas zone command from the current verified v2 snapshot.
    /// Call from a separate Task — never synchronously inside `runCatalog`'s `onEvent` callback.
    func sendZoneCommand(
        _ input: ZoneCommandInput,
        dragToken: String? = nil,
        timeoutSeconds: Double = 10,
        syncFallbackSeconds: Double = 0.05
    ) async throws -> ZoneCommandOutcome {
        guard let snapshot = latestSnapshot else { throw Failure.invalidMessage }
        let kind = try Self.buildZoneCommandKind(input, snapshot: snapshot)
        return try await signAndDispatchZoneCommand(
            kind: kind, dragToken: dragToken,
            timeoutSeconds: timeoutSeconds, syncFallbackSeconds: syncFallbackSeconds
        )
    }

    /// Finalize a zone drag with a single signed `move_zone` command and outer-envelope `drag_token`.
    func finishZoneDrag(
        _ zone: CatalogZone,
        worldOrigin: SpaceCanvasPoint,
        dragToken: String,
        timeoutSeconds: Double = 10,
        syncFallbackSeconds: Double = 0.05
    ) async throws -> ZoneCommandOutcome {
        guard let baseZoneRev = SpaceDrag.parseRevision(zone.revision, minimum: 1),
              worldOrigin.x.isFinite, worldOrigin.y.isFinite else { throw Failure.invalidMessage }
        return try await signAndDispatchZoneCommand(
            kind: .moveZone(zoneId: zone.zoneId, baseZoneRevision: baseZoneRev, worldOrigin: worldOrigin),
            dragToken: dragToken, timeoutSeconds: timeoutSeconds, syncFallbackSeconds: syncFallbackSeconds
        )
    }

    /// Finalize a card drag with a single signed `move_canvas_item` command and outer-envelope `drag_token`.
    func finishItemDrag(
        _ item: CatalogItem,
        zone: CatalogZone?,
        targetWorldOrigin: SpaceCanvasPoint,
        dragToken: String,
        timeoutSeconds: Double = 10,
        syncFallbackSeconds: Double = 0.05
    ) async throws -> ZoneCommandOutcome {
        guard let baseItemRev = item.itemRevision.flatMap({ SpaceDrag.parseRevision($0, minimum: 0) }),
              targetWorldOrigin.x.isFinite, targetWorldOrigin.y.isFinite else { throw Failure.invalidMessage }
        let expectedZoneId: String?
        let baseZoneRev: UInt64?
        if let z = item.zoneId {
            guard let zone, zone.zoneId == z,
                  let rev = SpaceDrag.parseRevision(zone.revision, minimum: 1) else {
                throw Failure.invalidMessage
            }
            expectedZoneId = z
            baseZoneRev = rev
        } else {
            expectedZoneId = nil
            baseZoneRev = nil
        }
        return try await signAndDispatchZoneCommand(
            kind: .moveCanvasItem(
                itemId: item.itemId, baseItemRevision: baseItemRev,
                expectedZoneId: expectedZoneId, baseZoneRevision: baseZoneRev,
                targetWorldOrigin: targetWorldOrigin
            ),
            dragToken: dragToken, timeoutSeconds: timeoutSeconds, syncFallbackSeconds: syncFallbackSeconds
        )
    }

    private func signAndDispatchZoneCommand(
        kind: SpaceZoneCommandKind,
        dragToken: String?,
        timeoutSeconds: Double,
        syncFallbackSeconds: Double
    ) async throws -> ZoneCommandOutcome {
        guard canSendZoneCommands(),
              let snapshot = latestSnapshot,
              let generation = snapshot.accessGeneration,
              let transport = catalogTransport else {
            throw Failure.invalidMessage
        }
        if let dragToken {
            // Released/expired tokens are allowed through to the host for late-finish arbitration.
            guard dragSubscribed, zoneDragSubscribed, Self.dragCounter(dragToken) != nil else {
                throw Failure.invalidMessage
            }
        }
        let startEpoch = catalogEpoch
        activeSyncFallbackSeconds = syncFallbackSeconds
        zoneSigning = true
        let prepared: PreparedZoneCommand
        do {
            let opId = "op-" + UUID().uuidString.lowercased()
            let op = try SharedSpaceSyncEngine.signZoneCommand(
                identity: identity,
                command: SpaceZoneCommand(
                    opId: opId,
                    spaceId: spaceId,
                    accessGeneration: generation,
                    createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                    kind: kind
                )
            )
            let opData = try JSONEncoder().encode(op)
            var frameObj: [String: String] = [
                "type": "SPACE_ZONE_COMMAND",
                "operation": String(decoding: opData, as: UTF8.self)
            ]
            if let dragToken {
                frameObj["drag_token"] = dragToken
            }
            let frame = try JSONEncoder().encode(frameObj)
            guard frame.count <= zoneFrameLimit(for: transport) else {
                throw Failure.invalidMessage
            }
            guard stopped == nil, catalogEpoch == startEpoch, guestRole == .member,
                  catalogTransport === transport, transport.isOpen, !catalogRefreshing,
                  latestSnapshot?.accessGeneration == generation,
                  latestSnapshot?.supportsZoneCommands == true, pendingZone == nil else {
                throw Failure.invalidMessage
            }
            prepared = PreparedZoneCommand(
                id: op.opId,
                frame: frame,
                spaceId: spaceId,
                deviceId: identity.deviceId,
                publicKeyB64: identity.publicKeyB64,
                accessGeneration: generation
            )
        } catch {
            zoneSigning = false
            throw error
        }
        zoneSigning = false
        return try await dispatchPreparedZone(
            prepared, transport: transport, startEpoch: startEpoch,
            timeoutSeconds: timeoutSeconds, syncFallbackSeconds: syncFallbackSeconds
        )
    }

    /// Explicitly resend the exact saved bytes and id only when room, device, key, and generation still match.
    func retryZoneCommand(
        _ prepared: PreparedZoneCommand,
        timeoutSeconds: Double = 10,
        syncFallbackSeconds: Double = 0.05
    ) async throws -> ZoneCommandOutcome {
        guard Self.isNonBlankIdentifier(prepared.id),
              !prepared.frame.isEmpty,
              canSendZoneCommands(),
              let snapshot = latestSnapshot,
              let generation = snapshot.accessGeneration,
              let transport = catalogTransport,
              prepared.spaceId == spaceId,
              prepared.deviceId == identity.deviceId,
              prepared.publicKeyB64 == identity.publicKeyB64,
              prepared.accessGeneration == generation else {
            throw Failure.invalidMessage
        }
        activeSyncFallbackSeconds = syncFallbackSeconds
        return try await dispatchPreparedZone(
            prepared, transport: transport, startEpoch: catalogEpoch,
            timeoutSeconds: timeoutSeconds, syncFallbackSeconds: syncFallbackSeconds
        )
    }

    private func handleMoveTimeout(id: String, epoch: UInt64) {
        guard catalogEpoch == epoch, moves.remove(id) != nil else { return }
        moveTimers.removeValue(forKey: id)?.cancel()
        if expiredMoves.count > 64 { expiredMoves.removeAll() }
        expiredMoves.insert(id)
        triggerCatalogRefresh()
    }

    @discardableResult
    func move(_ item: CatalogItem, x: Double, y: Double, dragToken: String? = nil,
              timeoutSeconds: Double = 10) throws -> String {
        guard let transport = catalogTransport, stopped == nil, transport.isOpen,
              !zoneSigning, pendingZone == nil, moves.count < 16, item.zoneId == nil, x.isFinite, y.isFinite,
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
        var frame = ["type": "SPACE_MOVE", "operation": String(decoding: try JSONEncoder().encode(op), as: UTF8.self)]
        if let dragToken {
            // The host arbitrates late finishes, including already released tokens.
            guard dragSubscribed, Self.dragCounter(dragToken) != nil else { throw Failure.invalidMessage }
            frame["drag_token"] = dragToken
        }
        let data = try JSONEncoder().encode(frame)
        guard data.count <= 4096 else { throw Failure.invalidMessage }
        try transport.send(data)
        let opId = op.opId
        let startEpoch = catalogEpoch
        moves.insert(opId)
        moveTimers[opId] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(timeoutSeconds)) } catch { return }
            await self?.handleMoveTimeout(id: opId, epoch: startEpoch)
        }
        return opId
    }

    struct ZoneDeltaItem: Sendable {
        let itemId: String
        let boardX: Double
        let boardY: Double
    }

    struct ZoneDelta: Sendable {
        let version: Int
        let kind: String
        let accessGeneration: String
        let zoneId: String
        let baseZoneRevision: String
        let zoneRevision: String
        let boardX: Double
        let boardY: Double
        let items: [ZoneDeltaItem]
    }

    private struct Change: Decodable {
        let type: String
        let revision: String
        let base: String?
        let replacementPresent: Bool
        let replacement: CatalogItem?
        let zoneDeltaPresent: Bool
        let zoneDelta: ZoneDelta?

        private enum CodingKeys: String, CodingKey {
            case type, revision, base, replacement, zoneDelta
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = try c.decode(String.self, forKey: .type)
            revision = try c.decode(String.self, forKey: .revision)
            base = try? c.decode(String.self, forKey: .base)
            replacementPresent = c.contains(.replacement)
            replacement = replacementPresent ? (try? c.decode(CatalogItem.self, forKey: .replacement)) : nil
            zoneDeltaPresent = c.contains(.zoneDelta)
            if zoneDeltaPresent, let raw = try? c.decode(RawZoneDelta.self, forKey: .zoneDelta) {
                zoneDelta = raw.toZoneDelta()
            } else {
                zoneDelta = nil
            }
        }

        private struct RawZoneDelta: Decodable {
            let version: OptionalZoneCommandsVersion
            let kind: String
            let accessGeneration: String
            let zoneId: String
            let baseZoneRevision: String
            let zoneRevision: String
            let boardX: Double
            let boardY: Double
            let items: [RawItem]

            struct RawItem: Decodable {
                let itemId: String
                let boardX: Double
                let boardY: Double
            }

            func toZoneDelta() -> ZoneDelta? {
                guard version.isV1, boardX.isFinite, boardY.isFinite else { return nil }
                var parsed = [ZoneDeltaItem]()
                parsed.reserveCapacity(items.count)
                for item in items {
                    guard item.boardX.isFinite, item.boardY.isFinite else { return nil }
                    parsed.append(ZoneDeltaItem(itemId: item.itemId, boardX: item.boardX, boardY: item.boardY))
                }
                return ZoneDelta(
                    version: 1,
                    kind: kind,
                    accessGeneration: accessGeneration,
                    zoneId: zoneId,
                    baseZoneRevision: baseZoneRevision,
                    zoneRevision: zoneRevision,
                    boardX: boardX,
                    boardY: boardY,
                    items: parsed
                )
            }
        }
    }

    static func applyZoneDelta(
        _ delta: ZoneDelta,
        base: String?,
        revision: UInt64,
        to previous: Snapshot
    ) -> Snapshot? {
        guard let generation = previous.accessGeneration,
              revision > 0, revision - 1 == previous.revision,
              base == String(previous.revision),
              delta.version == 1, delta.kind == "move_zone",
              delta.accessGeneration == String(generation),
              (try? SharedSpaceValidator.validateIdentifier(delta.zoneId, field: "zone_id")) != nil,
              let baseZoneRev = UInt64(delta.baseZoneRevision), baseZoneRev > 0,
              String(baseZoneRev) == delta.baseZoneRevision,
              let newZoneRev = UInt64(delta.zoneRevision), newZoneRev > 0,
              String(newZoneRev) == delta.zoneRevision,
              baseZoneRev < UInt64.max, newZoneRev == baseZoneRev + 1,
              let zoneIndex = previous.zones.firstIndex(where: { $0.zoneId == delta.zoneId }) else {
            return nil
        }
        let zone = previous.zones[zoneIndex]
        guard zone.revision == delta.baseZoneRevision,
              delta.boardX.isFinite, delta.boardY.isFinite,
              SpaceBoardPosition(x: delta.boardX, y: delta.boardY, width: zone.boardWidth,
                                 height: zone.boardHeight, zIndex: zone.boardZIndex).isValidCanvasFrame else {
            return nil
        }
        var updates = [String: (x: Double, y: Double)](minimumCapacity: delta.items.count)
        for entry in delta.items {
            guard (try? SharedSpaceValidator.validateIdentifier(entry.itemId, field: "item_id")) != nil,
                  entry.boardX.isFinite, entry.boardY.isFinite,
                  updates[entry.itemId] == nil else {
                return nil
            }
            updates[entry.itemId] = (entry.boardX, entry.boardY)
        }
        var matched = 0
        var nextItems = previous.items
        for i in nextItems.indices {
            let item = nextItems[i]
            guard item.zoneId == delta.zoneId else { continue }
            guard let update = updates[item.itemId],
                  let width = item.boardWidth, let height = item.boardHeight, let zIndex = item.boardZIndex,
                  SpaceBoardPosition(x: update.x, y: update.y, width: width, height: height,
                                     zIndex: zIndex).isValidCanvasFrame else {
                return nil
            }
            nextItems[i] = item.withPosition(boardX: update.x, boardY: update.y)
            matched += 1
        }
        guard matched == updates.count else { return nil }
        var nextZones = previous.zones
        nextZones[zoneIndex] = CatalogZone(
            zoneId: zone.zoneId, title: zone.title, revision: delta.zoneRevision,
            boardX: delta.boardX, boardY: delta.boardY, boardWidth: zone.boardWidth,
            boardHeight: zone.boardHeight, boardZIndex: zone.boardZIndex
        )
        return Snapshot(
            revision: revision,
            title: previous.title,
            preferredView: previous.preferredView,
            pageCount: 0,
            items: nextItems,
            zones: nextZones,
            accessGeneration: previous.accessGeneration,
            supportsZoneCommands: previous.supportsZoneCommands, supportsCursors: previous.supportsCursors,
            supportsDrag: previous.supportsDrag, supportsZoneDrag: previous.supportsZoneDrag,
            supportsFileStatus: previous.supportsFileStatus, supportsTransferControl: previous.supportsTransferControl,
            supportsDirectLink: previous.supportsDirectLink
        )
    }

    #if DEBUG
    /// Decode and apply a `SPACE_CATALOG_CHANGED` `zone_delta` frame for deterministic vector tests.
    static func applyZoneDeltaFrameForTesting(_ data: Data, to previous: Snapshot) -> Snapshot? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard data.count <= 65_536,
              let change = try? decoder.decode(Change.self, from: data),
              change.type == "SPACE_CATALOG_CHANGED",
              !change.replacementPresent,
              change.zoneDeltaPresent,
              let delta = change.zoneDelta,
              let revision = UInt64(change.revision), String(revision) == change.revision else {
            return nil
        }
        return applyZoneDelta(delta, base: change.base, revision: revision, to: previous)
    }
    #endif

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
            resetZoneState()
            transport?.close()
            stop()
        }
        var candidates: [(String, String?)] = []
        var offered = false
        var opened = false
        var delivered: UInt64?
        var wanted: UInt64 = 0
        var retries = 0
        activeReader = CatalogReader(expectedSpaceId: spaceId)
        catalogRefreshing = true
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            for await input in events {
                try Task.checkCancellation()
                switch input {
                case .guest(.checking): await onEvent(.checking)
                case .guest(.waitingForApproval): await onEvent(.waitingForApproval)
                case .guest(.admitted(let admission)):
                    guestRole = admission.role
                    directIceServers = admission.iceServers
                    let rawPeer = try P2PDefaultTransport.makeSpaceTransport(iceServers: admission.iceServers)
                    #if DEBUG
                    let peer = debugTransportWrapper?(rawPeer) ?? rawPeer
                    #else
                    let peer = rawPeer
                    #endif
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
                    catalogRefreshing = true
                    activeReader = CatalogReader(expectedSpaceId: spaceId)
                    #if DEBUG
                    let initialReq = debugForceCatalogV1 ? CatalogReader.firstRequestV1 : CatalogReader.firstRequest
                    #else
                    let initialReq = CatalogReader.firstRequest
                    #endif
                    try transport.send(initialReq)
                case .channel(.dataChannelMessage(let data)):
                    guard let transport, opened, stopped == nil else { throw Failure.invalidMessage }
                    try await processCatalogMessage(
                        data, transport: transport, decoder: decoder,
                        delivered: &delivered, wanted: &wanted, retries: &retries, onEvent: onEvent
                    )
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

    private func processCatalogMessage(
        _ data: Data,
        transport: any P2PDataChannelTransport,
        decoder: JSONDecoder,
        delivered: inout UInt64?,
        wanted: inout UInt64,
        retries: inout Int,
        onEvent: @Sendable (CatalogEvent) async -> Void
    ) async throws {
        // Handle SPACE_FILE_STATUS_* and SPACE_ZONE_RESULT before Change and CatalogReader.append;
        // invalid/oversized/foreign replies are ignored safely without breaking catalog sync.
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let type = object?["type"] as? String, SpaceDirectSignal.handles(type) {
            if directSubscribed, let signal = try? SpaceDirectSignal.decode(data) {
                reconcileTransfers()
                if let slot = transfers[signal.transferId], slot.grant?.grantId == signal.grantId {
                    await slot.link?.receive(signal)
                }
            }
            return
        }
        if let type = object?["type"] as? String, SpaceTransferControl.handles(type) {
            if transferSubscribed, let frame = try? SpaceTransferControl.decode(data) {
                await receiveTransferControl(frame)
            }
            return
        }
        if let object, let type = object["type"] as? String, SpaceFileStatus.isFileStatusMessageType(type) {
            handleFileStatusFrame(type: type, data: data)
            return
        }
        if let object, object["type"] as? String == "SPACE_DRAG_EVENT" {
            if data.count <= SpaceCursor.maxBytes { receiveDragEvent(object) }
            return
        }
        if let rawObj = object, rawObj["type"] as? String == "SPACE_ZONE_RESULT" {
            if let parsed = Self.parseZoneResult(data: data, object: rawObj),
               let entry = pendingZone, entry.ack == nil,
               entry.epoch == catalogEpoch, entry.id == parsed.id {
                handleZoneResult(parsed, entry: entry)
                await onEvent(.zoneResult(id: parsed.id, status: parsed.status.rawValue, revision: parsed.revision))
            }
            return
        }
        if data.count <= 512, let response = try? decoder.decode([String: String].self, from: data),
           response["type"] == "SPACE_MOVE_RESULT" {
            guard let id = response["id"], let status = response["status"],
                  ["applied", "duplicate", "conflict", "denied"].contains(status) else {
                throw Failure.invalidMessage
            }
            if moves.remove(id) != nil {
                moveTimers.removeValue(forKey: id)?.cancel()
                await onEvent(.moveResult(id: id, status: status))
            } else if expiredMoves.remove(id) != nil {
                return
            } else {
                throw Failure.invalidMessage
            }
            return
        }
        if data.count <= 65536, let change = try? decoder.decode(Change.self, from: data),
           change.type == "SPACE_CATALOG_CHANGED", let revision = UInt64(change.revision), String(revision) == change.revision {
            wanted = max(wanted, revision)
            if !catalogRefreshing, let previous = latestSnapshot {
                if change.zoneDeltaPresent {
                    if !change.replacementPresent, let delta = change.zoneDelta,
                       let snapshot = Self.applyZoneDelta(delta, base: change.base, revision: revision, to: previous) {
                        delivered = revision
                        latestSnapshot = snapshot
                        handleZoneCatalogPublished(revision)
                        await onEvent(.snapshot(snapshot))
                        return
                    }
                } else if revision > 0, revision - 1 == previous.revision,
                          change.base == String(previous.revision), let item = change.replacement,
                          let index = previous.items.firstIndex(where: { $0.itemId == item.itemId }),
                          item.canReplace(previous.items[index], generation: previous.accessGeneration) {
                    var items = previous.items
                    items[index] = item
                    let snapshot = Snapshot(revision: revision, title: previous.title,
                        preferredView: previous.preferredView, pageCount: 0, items: items,
                        zones: previous.zones, accessGeneration: previous.accessGeneration,
                        supportsZoneCommands: previous.supportsZoneCommands, supportsCursors: previous.supportsCursors,
                        supportsDrag: previous.supportsDrag, supportsZoneDrag: previous.supportsZoneDrag,
                        supportsFileStatus: previous.supportsFileStatus, supportsTransferControl: previous.supportsTransferControl,
                        supportsDirectLink: previous.supportsDirectLink)
                    delivered = revision
                    latestSnapshot = snapshot
                    handleZoneCatalogPublished(revision)
                    await onEvent(.snapshot(snapshot))
                    return
                }
            }
            if !catalogRefreshing, let delivered, wanted > delivered {
                triggerCatalogRefresh()
            }
            return
        }
        guard catalogRefreshing, var reader = activeReader else { throw Failure.invalidMessage }
        do {
            let result = try reader.append(data)
            activeReader = reader
            switch result {
            case .request(let request):
                try transport.send(request)
            case .complete(let snapshot):
                guard snapshot.revision >= max(wanted, delivered ?? 0) else { throw Failure.invalidMessage }
                if let latest = latestSnapshot {
                    guard (latest.accessGeneration == nil) == (snapshot.accessGeneration == nil),
                          (snapshot.accessGeneration ?? 0) >= (latest.accessGeneration ?? 0) else {
                        throw Failure.invalidMessage
                    }
                }
                latestSnapshot = snapshot
                configureCursors(snapshot)
                configureDrags(snapshot)
                configureFileStatus(snapshot)
                configureTransferControl(snapshot)
                delivered = snapshot.revision
                catalogRefreshing = false
                activeReader = nil
                retries = 0
                timeout?.cancel()
                handleZoneCatalogPublished(snapshot.revision)
                await onEvent(.snapshot(snapshot))
            }
        } catch {
            // Keep the previous complete snapshot visible while recovering a malformed page.
            guard retries < 3, stopped == nil, transport.isOpen else { throw Failure.invalidMessage }
            retries += 1
            activeReader = CatalogReader(expectedSpaceId: spaceId)
            catalogRefreshing = true
            try transport.send(CatalogReader.firstRequest)
        }
    }

    #if DEBUG
    /// Deterministic test harness exercising the exact production `runCatalog` message loop on a mock transport.
    func runCatalogForTesting(
        role: SpaceRole,
        transport: any P2PDataChannelTransport,
        organizerId: String? = nil,
        organizerPublicKey: String? = nil,
        onEvent: @Sendable (CatalogEvent) async -> Void = { _ in }
    ) async throws {
        guard !started, stopped == nil else { throw Failure.alreadyStarted }
        started = true
        guestRole = role
        self.organizer = organizerId
        self.organizerPublicKey = organizerPublicKey
        catalogTransport = transport
        activeReader = CatalogReader(expectedSpaceId: spaceId)
        catalogRefreshing = true
        var delivered: UInt64?
        var wanted: UInt64 = 0
        var retries = 0
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        defer {
            catalogTransport = nil
            moves.removeAll()
            resetZoneState()
            transport.close()
            stop()
        }
        try transport.send(CatalogReader.firstRequest)
        for await event in transport.events {
            guard stopped == nil else { break }
            try Task.checkCancellation()
            switch event {
            case .dataChannelMessage(let data):
                try await processCatalogMessage(
                    data, transport: transport, decoder: decoder,
                    delivered: &delivered, wanted: &wanted, retries: &retries, onEvent: onEvent
                )
            case .error, .dataChannelClosed, .connectionStateChanged(.failed):
                end("CHANNEL_CLOSED")
                await onEvent(.ended("CHANNEL_CLOSED"))
                return
            default:
                break
            }
        }
        end("CANCELLED")
        await onEvent(.ended(stopped ?? "CANCELLED"))
    }
    #endif

    // MARK: - Live File Availability Status (S4.2a)

    func setFileStatusHandler(_ handler: (@Sendable (SpaceFileStatusEvent) -> Void)?) {
        fileStatusHandler = handler
    }

    func setLocalBindingsStore(_ store: SharedSpaceStore?) {
        localBindingsStore = store
        localBindingsLoaded = false
        cachedBindingsByItem.removeAll()
    }

    func setLocalFileBindings(_ bindings: [SpaceLocalFileBinding]) {
        var map: [String: SpaceLocalFileBinding] = [:]
        map.reserveCapacity(bindings.count)
        for binding in bindings where binding.spaceId == spaceId {
            map[binding.itemId] = binding
        }
        cachedBindingsByItem = map
        localBindingsLoaded = true
    }

    func setLocalFileSource(_ source: any SpaceLocalFileSource) {
        localFileSource = source
    }

    func fileStatus(for itemId: String, expectedContentVersion: String? = nil) -> SpaceLiveFileStatus? {
        guard stopped == nil else { return nil }
        return fileStatusStore.status(for: itemId, expectedContentVersion: expectedContentVersion)
    }

    func allFileStatuses() -> [String: SpaceLiveFileStatus] {
        guard stopped == nil else { return [:] }
        return fileStatusStore.allStatuses()
    }

    func currentCheckSessionId() -> String? {
        fileStatusCheckSessionId
    }

    func relinkOrUpdateLocalBinding(_ binding: SpaceLocalFileBinding) {
        guard binding.spaceId == spaceId else { return }
        ensureLocalBindingsLoaded()
        cachedBindingsByItem[binding.itemId] = binding
        reverifyOwnedFiles(itemIds: [binding.itemId])
    }

    func reverifyOwnedFiles(itemIds: [String]? = nil) {
        guard stopped == nil,
              let snapshot = latestSnapshot,
              snapshot.supportsFileStatus,
              let generation = fileStatusGeneration,
              let checkSessionId = fileStatusCheckSessionId,
              let transport = catalogTransport, transport.isOpen else {
            return
        }
        let targetIds: [String]
        if let itemIds {
            targetIds = itemIds
        } else {
            targetIds = snapshot.items
                .filter { $0.kind == .file && $0.authorDeviceId == identity.deviceId }
                .map(\.itemId)
        }
        guard !targetIds.isEmpty else { return }

        var invalidateItems: [SpaceFileStatus.InvalidateItem] = []
        var itemsToVerify: [(item: CatalogItem, checkSeq: UInt64, epoch: UInt64)] = []
        let requested = Set(targetIds)
        for item in snapshot.items where item.kind == .file && item.authorDeviceId == identity.deviceId
            && requested.contains(item.itemId) {
            let itemId = item.itemId
            let nextSeq = (ownerCheckSeqByItem[itemId] ?? 0) + 1
            ownerCheckSeqByItem[itemId] = nextSeq
            let nextEpoch = (ownerCheckEpochByItem[itemId] ?? 0) + 1
            ownerCheckEpochByItem[itemId] = nextEpoch
            invalidateItems.append(SpaceFileStatus.InvalidateItem(
                itemId: itemId,
                minCheckSequence: nextSeq
            ))
            itemsToVerify.append((item, nextSeq, nextEpoch))
        }
        guard !invalidateItems.isEmpty else { return }
        for (id, slot) in transfers where slot.owner == identity.deviceId && requested.contains(slot.itemId) {
            retireTransfer(id, reason: "unavailable", notifyHost: true)
        }

        let maxInv = min(
            SpaceFileStatus.Limits.maxInvalidateFrameBytes,
            transport.negotiatedMaxMessageSize > 0
                ? transport.negotiatedMaxMessageSize
                : SpaceFileStatus.Limits.maxInvalidateFrameBytes
        )
        guard let frames = SpaceFileStatus.packInvalidations(
            spaceId: spaceId, accessGeneration: generation, checkSessionId: checkSessionId,
            items: invalidateItems, maxBytes: maxInv
        ) else {
            transport.close()
            end("CHANNEL_CLOSED")
            return
        }
        do {
            for frame in frames { try transport.send(frame) }
        } catch {
            // The host must retire this session instead of advertising stale availability.
            transport.close()
            end("CHANNEL_CLOSED")
            return
        }
        launchOwnedVerification(
            itemsToVerify: itemsToVerify,
            generation: generation,
            checkSessionId: checkSessionId
        )
    }

    private static func mapEndReasonToAvailabilityReason(_ reason: String) -> SpaceFileAvailabilityReason {
        switch reason {
        case "SPACE_ACCESS_DENIED": return .requesterAccessDenied
        case "SPACE_PAUSED": return .spacePaused
        case "SPACE_EXPIRED": return .spaceExpired
        case "SPACE_CLOSED": return .spaceClosed
        default: return .organizerOffline
        }
    }

    private func resetFileStatusState(reason: SpaceFileAvailabilityReason) {
        resetTransferControl(reason: reason == .requesterAccessDenied ? "revoked" : "disconnected")
        for task in ownerCheckTasks.values { task.cancel() }
        ownerCheckTasks.removeAll()
        ownerCheckSeqByItem.removeAll()
        ownerCheckEpochByItem.removeAll()
        ownerInFlightItems.removeAll()
        fileStatusSubscribed = false
        fileStatusGeneration = nil
        fileStatusCheckSessionId = nil
        fileStatusResyncRetries = 0
        if let event = fileStatusStore.reset(reason: reason) {
            fileStatusHandler?(event)
        }
    }

    private func ensureLocalBindingsLoaded() {
        guard !localBindingsLoaded else { return }
        localBindingsLoaded = true
        guard let store = localBindingsStore,
              let list = try? store.loadLocalBindings(spaceId: spaceId) else {
            return
        }
        var map: [String: SpaceLocalFileBinding] = [:]
        map.reserveCapacity(list.count)
        for binding in list where binding.spaceId == spaceId {
            map[binding.itemId] = binding
        }
        cachedBindingsByItem = map
    }

    private func configureFileStatus(_ snapshot: Snapshot) {
        #if DEBUG
        if debugDisableFileStatusSubscription {
            resetFileStatusState(reason: .organizerOffline)
            return
        }
        #endif
        guard snapshot.supportsFileStatus,
              let generation = snapshot.accessGeneration,
              let transport = catalogTransport, transport.isOpen,
              stopped == nil else {
            resetFileStatusState(reason: .organizerOffline)
            return
        }
        // Catalog rows have no content version. Never pin the previous live status as
        // an authoritative version across catalog refreshes or generation changes.
        if let cleared = fileStatusStore.beginGeneration(generation, catalogFileVersions: [:]) {
            fileStatusHandler?(cleared)
        }
        if fileStatusGeneration != generation {
            resetTransferControl(reason: "revoked")
            for task in ownerCheckTasks.values { task.cancel() }
            ownerCheckTasks.removeAll()
            ownerCheckSeqByItem.removeAll()
            ownerCheckEpochByItem.removeAll()
            ownerInFlightItems.removeAll()
            fileStatusCheckSessionId = nil
            fileStatusSubscribed = false
            fileStatusResyncRetries = 0
            fileStatusGeneration = generation
        }
        guard !fileStatusSubscribed else {
            scheduleOwnedFileVerificationIfNeeded()
            return
        }
        sendFileStatusSubscribe(generation: generation, transport: transport)
    }

    private func sendFileStatusSubscribe(generation: UInt64, transport: any P2PDataChannelTransport) {
        let maxCtrl = min(
            SpaceFileStatus.Limits.maxControlFrameBytes,
            transport.negotiatedMaxMessageSize > 0
                ? transport.negotiatedMaxMessageSize
                : SpaceFileStatus.Limits.maxControlFrameBytes
        )
        guard let data = SpaceFileStatus.SubscribeFrame(accessGeneration: generation).encoded(maxBytes: maxCtrl) else {
            return
        }
        do {
            try transport.send(data)
            fileStatusSubscribed = true
        } catch {
            fileStatusSubscribed = false
        }
    }

    private func triggerFileStatusResync() {
        guard stopped == nil,
              let generation = fileStatusGeneration,
              let transport = catalogTransport, transport.isOpen else {
            return
        }
        guard fileStatusResyncRetries < SpaceFileStatus.Limits.maxSnapshotResyncRetries else {
            resetFileStatusState(reason: .organizerOffline)
            return
        }
        fileStatusStore.discardForResync()
        reconcileTransfers()
        fileStatusHandler?(.cleared(reason: .ownerOffline))
        fileStatusResyncRetries += 1
        sendFileStatusSubscribe(generation: generation, transport: transport)
    }

    private func handleFileStatusFrame(type: String, data: Data) {
        guard stopped == nil, fileStatusSubscribed,
              let generation = fileStatusGeneration,
              let transport = catalogTransport else {
            return
        }
        let maxFrame = min(
            SpaceFileStatus.Limits.maxFrameBytes,
            transport.negotiatedMaxMessageSize > 0
                ? transport.negotiatedMaxMessageSize
                : SpaceFileStatus.Limits.maxFrameBytes
        )
        switch type {
        case SpaceFileStatus.sessionType:
            guard let frame = SpaceFileStatus.SessionFrame.decode(
                data,
                maxBytes: min(SpaceFileStatus.Limits.maxControlFrameBytes, maxFrame)
            ),
                  frame.spaceId == spaceId,
                  frame.accessGeneration == generation else {
                return
            }
            if fileStatusCheckSessionId != frame.checkSessionId {
                if fileStatusCheckSessionId != nil {
                    resetTransferControl(reason: "revoked")
                }
                for task in ownerCheckTasks.values { task.cancel() }
                ownerCheckTasks.removeAll()
                ownerCheckSeqByItem.removeAll()
                ownerCheckEpochByItem.removeAll()
                ownerInFlightItems.removeAll()
                fileStatusCheckSessionId = frame.checkSessionId
                if let snapshot = latestSnapshot { configureTransferControl(snapshot) }
            }
            scheduleOwnedFileVerificationIfNeeded()

        case SpaceFileStatus.snapshotType:
            guard let frame = SpaceFileStatus.SnapshotFrame.decode(data, maxBytes: maxFrame) else {
                triggerFileStatusResync()
                return
            }
            switch fileStatusStore.applySnapshotPage(frame) {
            case .ignored, .incomplete:
                break
            case .completed(let event):
                reconcileTransfers()
                fileStatusResyncRetries = 0
                fileStatusHandler?(event)
                scheduleOwnedFileVerificationIfNeeded()
            case .needsResync:
                triggerFileStatusResync()
            }

        case SpaceFileStatus.deltaType:
            guard let frame = SpaceFileStatus.DeltaFrame.decode(data, maxBytes: maxFrame) else {
                triggerFileStatusResync()
                return
            }
            switch fileStatusStore.applyDelta(frame) {
            case .ignored, .incomplete:
                break
            case .completed(let event):
                reconcileTransfers()
                fileStatusHandler?(event)
                if case .updated(let changed, _, _, _) = event {
                    let ownedPending = changed
                        .filter { $0.verificationState == .pending }
                        .map(\.itemId)
                    if !ownedPending.isEmpty {
                        scheduleOwnedFileVerificationIfNeeded(limitTo: Set(ownedPending))
                    }
                }
            case .needsResync:
                triggerFileStatusResync()
            }

        default:
            break
        }
    }

    private func scheduleOwnedFileVerificationIfNeeded(limitTo: Set<String>? = nil) {
        guard stopped == nil,
              let snapshot = latestSnapshot,
              snapshot.supportsFileStatus,
              let generation = fileStatusGeneration,
              let checkSessionId = fileStatusCheckSessionId else {
            return
        }
        var itemsToVerify: [(item: CatalogItem, checkSeq: UInt64, epoch: UInt64)] = []
        for item in snapshot.items where item.kind == .file && item.authorDeviceId == identity.deviceId {
            if let limitTo, !limitTo.contains(item.itemId) { continue }
            guard let status = fileStatusStore.status(for: item.itemId),
                  status.verificationState == .pending,
                  !status.contentVersion.isEmpty else {
                continue
            }
            if ownerInFlightItems.contains(item.itemId) { continue }
            let nextSeq = (ownerCheckSeqByItem[item.itemId] ?? 0) + 1
            ownerCheckSeqByItem[item.itemId] = nextSeq
            let nextEpoch = (ownerCheckEpochByItem[item.itemId] ?? 0) + 1
            ownerCheckEpochByItem[item.itemId] = nextEpoch
            itemsToVerify.append((item, nextSeq, nextEpoch))
        }
        guard !itemsToVerify.isEmpty else { return }
        launchOwnedVerification(
            itemsToVerify: itemsToVerify,
            generation: generation,
            checkSessionId: checkSessionId
        )
    }

    private func launchOwnedVerification(
        itemsToVerify: [(item: CatalogItem, checkSeq: UInt64, epoch: UInt64)],
        generation: UInt64,
        checkSessionId: String
    ) {
        ensureLocalBindingsLoaded()
        let currentSpaceId = spaceId
        let localDeviceId = identity.deviceId
        let bindingsSnapshot = cachedBindingsByItem
        let source = localFileSource
        var statusVersions: [String: String] = [:]
        var expectedSizes: [String: UInt64] = [:]
        for job in itemsToVerify {
            ownerInFlightItems.insert(job.item.itemId)
            if let live = fileStatusStore.status(for: job.item.itemId), !live.contentVersion.isEmpty {
                statusVersions[job.item.itemId] = live.contentVersion
            }
            if let sz = job.item.fileSizeBytes, sz >= 0 {
                expectedSizes[job.item.itemId] = UInt64(sz)
            }
        }

        let jobList = itemsToVerify.map { job in
            (
                item: job.item,
                checkSeq: job.checkSeq,
                epoch: job.epoch,
                contentVersion: statusVersions[job.item.itemId] ?? "",
                sizeBytes: expectedSizes[job.item.itemId] ?? 0,
                binding: bindingsSnapshot[job.item.itemId]
            )
        }

        let taskId = UUID()
        ownerCheckTasks[taskId] = Task { [weak self] in
            let results = await SpaceFileStatus.runBoundedVerifications(items: jobList) { job -> (String, UInt64, SpaceFileStatus.ReportItem, String?) in
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                if let binding = job.binding {
                    let expectedFp = binding.bindingFingerprint
                    let itemObj = SpaceItem(
                        itemId: job.item.itemId,
                        spaceId: currentSpaceId,
                        kind: .file,
                        authorDeviceId: localDeviceId,
                        title: job.item.title,
                        file: SpaceFileMetadata(
                            sourceDeviceId: localDeviceId,
                            displayName: job.item.title,
                            relativePath: job.item.title,
                            sizeBytes: job.sizeBytes,
                            mimeType: "application/octet-stream",
                            contentVersion: job.contentVersion,
                            sha256Hex: nil,
                            availability: .available
                        ),
                        revision: UInt64(job.item.itemRevision ?? "0") ?? 0,
                        createdAtMs: nowMs,
                        updatedAtMs: nowMs,
                        deleted: false
                    )
                    let outcome = await SharedSpaceOriginalVerifier.verifyOwnedOriginalAsync(
                        spaceId: currentSpaceId,
                        item: itemObj,
                        localDeviceId: localDeviceId,
                        binding: binding,
                        connectionId: checkSessionId,
                        accessGeneration: generation,
                        checkSequence: job.checkSeq,
                        nowMs: nowMs,
                        fileSource: source
                    )
                    switch outcome {
                    case .checked(let report, _):
                        return (
                            job.item.itemId,
                            job.epoch,
                            SpaceFileStatus.ReportItem(
                                itemId: report.itemId,
                                contentVersion: report.contentVersion,
                                checkSequence: report.checkSequence,
                                health: report.health,
                                checkedAtMs: report.checkedAtMs,
                                bindingFingerprint: report.bindingFingerprint
                            ),
                            expectedFp
                        )
                    case .foreignOwnerNotInspected, .invalidItem:
                        return (
                            job.item.itemId,
                            job.epoch,
                            SpaceFileStatus.ReportItem(
                                itemId: job.item.itemId,
                                contentVersion: job.contentVersion,
                                checkSequence: job.checkSeq,
                                health: .fileMoved,
                                checkedAtMs: nowMs,
                                bindingFingerprint: expectedFp
                            ),
                            expectedFp
                        )
                    }
                } else {
                    return (
                        job.item.itemId,
                        job.epoch,
                        SpaceFileStatus.ReportItem(
                            itemId: job.item.itemId,
                            contentVersion: job.contentVersion,
                            checkSequence: job.checkSeq,
                            health: .fileMoved,
                            checkedAtMs: nowMs,
                            bindingFingerprint: nil
                        ),
                        nil
                    )
                }
            }
            guard !Task.isCancelled, let self else { return }
            await self.finishOwnedVerificationBatch(
                results: results,
                generation: generation,
                checkSessionId: checkSessionId,
                taskId: taskId
            )
        }
    }

    private func finishOwnedVerificationBatch(
        results: [(String, UInt64, SpaceFileStatus.ReportItem, String?)],
        generation: UInt64,
        checkSessionId: String,
        taskId: UUID
    ) {
        ownerCheckTasks.removeValue(forKey: taskId)
        guard stopped == nil,
              fileStatusGeneration == generation,
              fileStatusCheckSessionId == checkSessionId,
              let transport = catalogTransport, transport.isOpen,
              let snapshot = latestSnapshot else {
            return
        }
        var reportsToSend: [SpaceFileStatus.ReportItem] = []
        reportsToSend.reserveCapacity(results.count)
        let ownedIds = Set(snapshot.items.lazy.filter { $0.kind == .file && $0.authorDeviceId == self.identity.deviceId }.map(\.itemId))
        var retry = Set<String>()
        for (itemId, epoch, report, expectedFp) in results {
            guard ownerCheckEpochByItem[itemId] == epoch else { continue }
            ownerInFlightItems.remove(itemId)
            guard ownedIds.contains(itemId), let live = fileStatusStore.status(for: itemId) else { continue }
            if live.contentVersion != report.contentVersion {
                if live.verificationState == .pending { retry.insert(itemId) }
                continue
            }
            let currentFp = cachedBindingsByItem[itemId]?.bindingFingerprint
            guard currentFp == expectedFp else { continue }
            if !report.contentVersion.isEmpty {
                reportsToSend.append(report)
            }
        }
        if !retry.isEmpty { scheduleOwnedFileVerificationIfNeeded(limitTo: retry) }
        guard !reportsToSend.isEmpty else { return }
        let maxFrame = min(
            SpaceFileStatus.Limits.maxFrameBytes,
            transport.negotiatedMaxMessageSize > 0
                ? transport.negotiatedMaxMessageSize
                : SpaceFileStatus.Limits.maxFrameBytes
        )
        guard let frames = SpaceFileStatus.packReportFrames(
            spaceId: spaceId,
            accessGeneration: generation,
            checkSessionId: checkSessionId,
            reports: reportsToSend,
            maxFrameBytes: maxFrame
        ) else {
            return
        }
        for frame in frames {
            try? transport.send(frame)
        }
    }
}

// MARK: - Direct transfer admission (S4.3b)

extension SharedSpaceGuestSession {
    private struct TransferSlot {
        let itemId: String
        let owner: String
        let version: String
        let grant: SpaceTransferGrant?
        let peerPublicKeyB64: String?
        let deadline: Task<Void, Never>
        var renewal: Task<Void, Never>?
        var link: SpaceDirectLink?
        var ready = false
    }

    private static let transferLimit = 32
    private static let transferHistoryLimit = 512

    func setTransferHandler(_ handler: (@Sendable (SpaceTransferControl) -> Void)?) {
        transferHandler = handler
    }

    func activeTransferGrants() -> [SpaceTransferGrant] {
        reconcileTransfers()
        return transfers.values.compactMap(\.grant)
    }

    nonisolated var downloadSpaceId: String { spaceId }

    func downloadFile(itemId: String, destination: URL, expectedContentVersion: String? = nil,
                      onProgress: @escaping @Sendable (SpaceFileDownloadEvent) -> Void) -> String? {
        guard directSubscribed,
              let size = latestSnapshot?.items.first(where: { $0.itemId == itemId })?.fileSizeBytes,
              size >= 0 else { return nil }
        let total = UInt64(size)
        let sha: String? = nil
        guard let status = fileStatus(for: itemId), status.isOriginalVerified,
              expectedContentVersion == nil || expectedContentVersion == status.contentVersion,
              let id = requestTransfer(itemId: itemId) else { return nil }
        if downloads[id] != nil { return id }
        guard let sink = try? SpaceFileDownload(destination: destination, spaceId: spaceId,
            itemId: itemId, version: status.contentVersion, total: total, expectedSHA: sha, report: onProgress)
        else {
            retireTransfer(id, reason: "cancelled", notifyHost: true)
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
        retireTransfer(id, reason: "cancelled", notifyHost: true)
    }

    func requestTransfer(itemId: String) -> String? {
        guard transferSubscribed, !catalogRefreshing, stopped == nil,
              fileStatusCheckSessionId != nil, let item = latestSnapshot?.items.first(where: { $0.itemId == itemId }),
              item.kind == .file, item.authorDeviceId != identity.deviceId,
              let status = fileStatus(for: itemId), status.isOriginalVerified else { return nil }
        reconcileTransfers()
        if let existing = transfers.first(where: { $0.value.itemId == itemId }) {
            return existing.key
        }
        guard transfers.count < Self.transferLimit else { return nil }
        let id = "xfer-\(UUID().uuidString.lowercased())"
        guard sendTransferControl(.request(transferId: id, itemId: itemId, contentVersion: status.contentVersion))
        else { return nil }
        transfers[id] = TransferSlot(
            itemId: itemId, owner: item.authorDeviceId, version: status.contentVersion,
            grant: nil, peerPublicKeyB64: nil,
            deadline: transferTimer(id, grantId: nil, milliseconds: 15_000)
        )
        return id
    }

    @discardableResult
    func cancelTransfer(transferId: String) -> Bool {
        guard transfers[transferId] != nil else { return false }
        downloads.removeValue(forKey: transferId)?.stop(discard: true)
        retireTransfer(transferId, reason: "cancelled", notifyHost: true)
        return true
    }

    private func transferTimer(_ id: String, grantId: String?, milliseconds: Int64) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(milliseconds)) } catch { return }
            await self?.expireTransfer(id, grantId: grantId)
        }
    }

    private func expireTransfer(_ id: String, grantId: String?) {
        guard let slot = transfers[id], slot.grant?.grantId == grantId else { return }
        retireTransfer(id, reason: "expired", notifyHost: true)
    }

    @discardableResult
    private func sendTransferControl(_ frame: SpaceTransferControl) -> Bool {
        guard stopped == nil, let transport = catalogTransport, transport.isOpen,
              let bytes = try? frame.encode(),
              transport.negotiatedMaxMessageSize <= 0 || bytes.count <= transport.negotiatedMaxMessageSize
        else { return false }
        do { try transport.send(bytes); return true } catch { return false }
    }

    private func retireTransfer(_ id: String, reason: String, notifyHost: Bool) {
        guard let slot = transfers.removeValue(forKey: id) else { return }
        downloads.removeValue(forKey: id)?.stop(discard: false)
        if let link = slot.link { Task { await link.close() } }
        slot.renewal?.cancel()
        slot.deadline.cancel()
        if slot.owner == identity.deviceId, let grant = slot.grant {
            retiredTransfers[id] = grant.expiresAtMs
        }
        if notifyHost { sendTransferControl(.cancel(transferId: id)) }
        transferHandler?(.ended(transferId: id, reason: reason))
    }

    private func resetTransferControl(reason: String) {
        transferSubscribed = false
        directSubscribed = false
        for id in transfers.keys { retireTransfer(id, reason: reason, notifyHost: stopped == nil) }
        if stopped != nil {
            retiredTransfers.removeAll()
            transferHandler = nil
            directReadyHandler = nil
            directIceServers.removeAll()
        }
    }

    private func configureTransferControl(_ snapshot: Snapshot) {
        guard snapshot.supportsTransferControl, organizer != nil, organizerPublicKey != nil,
              fileStatusSubscribed, snapshot.accessGeneration == fileStatusGeneration else {
            resetTransferControl(reason: "unavailable")
            return
        }
        if !transferSubscribed { transferSubscribed = sendTransferControl(.subscribe) }
        if transferSubscribed && snapshot.supportsDirectLink {
            if !directSubscribed { directSubscribed = sendTransferControl(.subscribeDirect) }
        } else if directSubscribed {
            directSubscribed = false
            for (id, slot) in transfers where slot.link != nil {
                retireTransfer(id, reason: "unavailable", notifyHost: true)
            }
        }
        reconcileTransfers()
    }

    private func reconcileTransfers() {
        guard !transfers.isEmpty else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for (id, slot) in transfers {
            if let grant = slot.grant, now < grant.issuedAtMs || now >= grant.expiresAtMs {
                retireTransfer(id, reason: "expired", notifyHost: true)
            } else if stopped != nil || catalogTransport?.isOpen != true || !transferSubscribed ||
                        fileStatus(for: slot.itemId, expectedContentVersion: slot.version)?.isOriginalVerified != true ||
                        latestSnapshot?.items.contains(where: {
                            $0.itemId == slot.itemId && $0.kind == .file && $0.authorDeviceId == slot.owner
                        }) != true {
                retireTransfer(id, reason: "unavailable", notifyHost: true)
            }
        }
    }

    private func receiveTransferControl(_ frame: SpaceTransferControl) async {
        switch frame {
        case .ended(let id, let reason):
            retireTransfer(id, reason: reason, notifyHost: false)
        case .grant(let grant, let peerKey):
            let id = grant.transferId
            let localOwner = grant.ownerDeviceId == identity.deviceId
            let localRequester = grant.requesterDeviceId == identity.deviceId
            guard localOwner != localRequester else { return }
            let existing = transfers[id]
            if let accepted = existing?.grant {
                guard accepted != grant || existing?.peerPublicKeyB64 != peerKey else { return }
                guard existing?.peerPublicKeyB64 == peerKey, accepted.grantId != grant.grantId,
                      accepted.ownerDeviceId == grant.ownerDeviceId,
                      accepted.requesterDeviceId == grant.requesterDeviceId,
                      accepted.itemId == grant.itemId, accepted.contentVersion == grant.contentVersion,
                      accepted.accessGeneration == grant.accessGeneration,
                      grant.issuedAtMs < accepted.expiresAtMs, grant.expiresAtMs > accepted.expiresAtMs
                else { return }
            }
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            retiredTransfers = retiredTransfers.filter { $0.value > now }
            let peerId = localOwner ? grant.requesterDeviceId : grant.ownerDeviceId
            // Catalog authorship and the authenticated room key are independent of the grant.
            // The owner's remote requester must still prove its identity on the direct channel.
            guard let organizer, let organizerPublicKey, grant.organizerDeviceId == organizer,
                  let generation = fileStatusGeneration, fileStatusCheckSessionId != nil,
                  let snapshot = latestSnapshot, snapshot.accessGeneration == generation,
                  let item = snapshot.items.first(where: { $0.itemId == grant.itemId && $0.kind == .file }),
                  item.authorDeviceId == grant.ownerDeviceId,
                  fileStatus(for: grant.itemId, expectedContentVersion: grant.contentVersion)?.isOriginalVerified == true,
                  peerKey != identity.publicKeyB64,
                  (peerId == organizer) == (peerKey == organizerPublicKey),
                  let key = try? P2PCrypto.base64UrlDecode(peerKey), P2PCrypto.base64UrlEncode(key) == peerKey,
                  (try? P256.Signing.PublicKey(x963Representation: key)) != nil,
                  localOwner
                    ? (existing?.grant != nil || existing == nil && transfers.count < Self.transferLimit && retiredTransfers[id] == nil &&
                       retiredTransfers.count + transfers.count < Self.transferHistoryLimit)
                    : (existing?.owner == item.authorDeviceId && existing?.itemId == item.itemId &&
                       existing?.version == grant.contentVersion),
                  (try? SharedSpaceCrypto.verifyTransferGrant(
                    grant, organizerPublicKeyB64: organizerPublicKey, expectedSpaceId: spaceId,
                    expectedAccessGeneration: generation, expectedOwnerDeviceId: item.authorDeviceId,
                    expectedRequesterDeviceId: localRequester ? identity.deviceId : peerId,
                    expectedItemId: item.itemId, expectedContentVersion: grant.contentVersion, nowMs: now
                  )) != nil else {
                if existing != nil { retireTransfer(id, reason: "denied", notifyHost: true) }
                else { sendTransferControl(.cancel(transferId: id)) }
                return
            }
            existing?.renewal?.cancel()
            if let link = existing?.link { Task { await link.close() } }
            existing?.deadline.cancel()
            transfers[id] = TransferSlot(
                itemId: item.itemId, owner: item.authorDeviceId, version: grant.contentVersion,
                grant: grant, peerPublicKeyB64: peerKey,
                deadline: transferTimer(id, grantId: grant.grantId, milliseconds: grant.expiresAtMs - now)
            )
            transferHandler?(frame)
        case let .connect(id, grantId, peer):
            guard directSubscribed else { return }
            reconcileTransfers()
            guard let slot = transfers[id], let grant = slot.grant, grant.grantId == grantId,
                  let key = slot.peerPublicKeyB64, slot.link == nil else { return }
            let expectedPeer = slot.owner == identity.deviceId ? grant.requesterDeviceId : slot.owner
            guard peer == expectedPeer else {
                retireTransfer(id, reason: "denied", notifyHost: true)
                return
            }
            let link = SpaceDirectLink(grant: grant, identity: identity, peerPublicKeyB64: key,
                                       iceServers: directIceServers) { [weak self] event in
                await self?.directEvent(event, grant: grant, peer: peer)
            }
            transfers[id]?.link = link
            await link.start()
        case .renew, .subscribe, .subscribeDirect, .request, .cancel:
            break
        }
    }
}

extension SharedSpaceGuestSession {
    func setDirectReadyHandler(_ handler: (@Sendable (String) -> Void)?) {
        directReadyHandler = handler
    }

    func readyTransferIds() -> [String] {
        reconcileTransfers()
        return transfers.compactMap { $0.value.ready ? $0.key : nil }
    }

    private func finishDisconnectedLink(_ grant: SpaceTransferGrant) {
        guard transfers[grant.transferId]?.grant == grant else { return }
        retireTransfer(grant.transferId, reason: "disconnected", notifyHost: true)
    }

    private func renewDirect(_ grant: SpaceTransferGrant) {
        reconcileTransfers()
        guard let slot = transfers[grant.transferId], slot.ready, slot.grant == grant else { return }
        sendTransferControl(.renew(transferId: grant.transferId, grantId: grant.grantId))
    }

    private func directEvent(_ event: SpaceDirectEvent, grant: SpaceTransferGrant, peer: String) async {
        let id = grant.transferId
        reconcileTransfers()
        guard directSubscribed, let slot = transfers[id], slot.grant == grant, slot.link != nil else { return }
        switch event {
        case .failed:
            // The remote endpoint may retire the old channel before the new grant arrives.
            // Stop using it immediately, but do not cancel its replacement.
            if slot.ready && grant.expiresAtMs - Int64(Date().timeIntervalSince1970 * 1000) <= 21_000 {
                transfers[id]?.ready = false
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    await self?.finishDisconnectedLink(grant)
                }
            } else {
                retireTransfer(id, reason: "disconnected", notifyHost: true)
            }
        case .signal(let signal):
            guard signal.transferId == id, signal.grantId == grant.grantId,
                  let transport = catalogTransport, transport.isOpen,
                  let data = try? signal.encode(),
                  transport.negotiatedMaxMessageSize <= 0 || data.count <= transport.negotiatedMaxMessageSize,
                  transport.bufferedAmount + data.count <= 512 * 1024 else {
                retireTransfer(id, reason: "disconnected", notifyHost: true)
                return
            }
            do { try transport.send(data) }
            catch { retireTransfer(id, reason: "disconnected", notifyHost: true) }
        case .ready:
            guard !slot.ready else { return }
            guard let organizer, let organizerPublicKey,
                  let generation = fileStatusGeneration, generation == grant.accessGeneration,
                  latestSnapshot?.accessGeneration == generation, fileStatusCheckSessionId != nil else {
                retireTransfer(id, reason: "unavailable", notifyHost: true)
                return
            }
            if slot.owner == identity.deviceId {
                // The organizer names the remote participant in CONNECT separately from the signed grant.
                let context = SpaceTransferContext(
                    organizerDeviceId: organizer, organizerPublicKeyB64: organizerPublicKey,
                    spaceId: spaceId, accessGeneration: generation, spaceExpiry: nil,
                    ownerDeviceId: identity.deviceId, requesterDeviceId: peer,
                    itemId: slot.itemId, contentVersion: slot.version, transferId: id
                )
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                do { try context.accept(grant, nowMs: now, replay: directReplay) }
                catch {
                    retireTransfer(id, reason: "denied", notifyHost: true)
                    return
                }
            }
            transfers[id]?.ready = true
            if grant.requesterDeviceId == identity.deviceId {
                transfers[id]?.renewal = grant.scheduleRenewal { [weak self] in
                    await self?.renewDirect(grant)
                }
            }
            directReadyHandler?(id)
            guard let link = transfers[id]?.link else { return }
            if grant.ownerDeviceId == identity.deviceId {
                ensureLocalBindingsLoaded()
                await link.serve(cachedBindingsByItem[grant.itemId])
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
                reconcileTransfers()
                guard transfers[id]?.grant == grant, transfers[id]?.ready == true, downloads[id] === sink else { return }
                try sink.publish(digest)
                retireTransfer(id, reason: "cancelled", notifyHost: true)
            } catch {
                guard transfers[id]?.grant == grant, downloads[id] === sink else { return }
                downloads.removeValue(forKey: id)?.stop(discard: true, failed: true)
                retireTransfer(id, reason: "cancelled", notifyHost: true)
            }
        }
    }
}
