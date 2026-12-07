import Darwin
import Foundation
import Network
import Security

struct MobileShareState: Equatable {
    var pairing = false
    var qrURL: URL?
    var peerName: String?
    var preparing = false
    var error: String?
}

struct LANIPv4Interface {
    let address: IPv4Address
    let mask: Data

    static func preferred() -> LANIPv4Interface? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var candidates: [(name: String, interface: LANIPv4Interface)] = []
        for entry in sequence(first: interfaces, next: { $0.pointee.ifa_next }) {
            let info = entry.pointee
            guard info.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  info.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let name = info.ifa_name.map({ String(cString: $0) }), name.hasPrefix("en"),
                  let raw = info.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET),
                  let rawMask = info.ifa_netmask else { continue }
            let address = LANShareManager.ipBytes(raw, family: AF_INET)
            let mask = LANShareManager.ipBytes(rawMask, family: AF_INET)
            guard LANShareManager.sameLANSubnet(local: address, remote: address, mask: mask),
                  let ipv4 = IPv4Address(address) else { continue }
            candidates.append((name, LANIPv4Interface(address: ipv4, mask: mask)))
        }
        return candidates.min { left, right in
            let leftLinkLocal = left.interface.address.rawValue.starts(with: [169, 254])
            let rightLinkLocal = right.interface.address.rawValue.starts(with: [169, 254])
            if leftLinkLocal != rightLinkLocal { return !leftLinkLocal }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }?.interface
    }
}

@MainActor
final class MobileShareServer {
    private struct Upload: Codable, Equatable, Sendable {
        enum State: String, Codable { case waiting, accepted, receiving, completed, declined, failed }
        let id: UUID
        let name: String
        let size: UInt64
        var state: State
    }

    private struct Snapshot: Codable, Equatable {
        let downloads: [MobileDownload.Listing]
        let upload: Upload?
        let notes: [LANNote]
    }

    private struct OfferBody: Decodable { let name: String; let size: UInt64 }
    private struct ConnectBody: Decodable { let name: String }
    private struct NoteBody: Decodable { let text: String }

    private struct Client {
        let token: String
        let address: Data
        var contact: ContinuousClock.Instant
        var events: UUID?
        var trustedDestination: URL?
    }

    private struct Request {
        let socket: MobileHTTPSocket
        let task: Task<Void, Never>
    }

    private let queue = DispatchQueue(label: "DownDone.MobileTransfer")
    private let clock = ContinuousClock()
    private weak var owner: LANShareManager?
    private var state = MobileShareState() {
        didSet { if state != oldValue { owner?.updateMobileState(state) } }
    }
    private var listener: NWListener?
    private var generation: UUID?
    private var host: String?
    private var pairingToken: String?
    private var client: Client?
    private var upload: Upload?
    private var destination: URL?
    private var uploadConnection: UUID?
    private var requests: [UUID: Request] = [:]
    private var fileStreams: Set<UUID> = []
    private var downloads: [MobileDownload] = []
    private var preparation: Task<MobileDownload, Error>?
    private var uploadTimer: Task<Void, Never>?
    private var lifetime: Task<Void, Never>?

    init(owner: LANShareManager) { self.owner = owner }

    func start() {
        guard listener == nil else { return }
        state = MobileShareState(pairing: true)
        do {
            guard let network = LANIPv4Interface.preferred() else {
                stop(error: L10n.t("Connect to a local network to pair your phone."))
                return
            }
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            params.preferNoProxies = true
            params.acceptLocalOnly = true
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(network.address), port: .any)
            let listener = try NWListener(using: params)
            let token = try Self.makeToken()
            let id = UUID()
            generation = id
            pairingToken = token
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, self.generation == id,
                          let address = LANShareManager.sourceAddress(connection.endpoint),
                          LANShareManager.sameLANSubnet(local: network.address.rawValue, remote: address, mask: network.mask),
                          self.requests.count < 16 else {
                        connection.forceCancel()
                        return
                    }
                    self.handleConnection(connection, address: address)
                }
            }
            listener.stateUpdateHandler = { [weak self] result in
                Task { @MainActor in
                    guard let self, self.generation == id else { return }
                    switch result {
                    case .ready:
                        guard let port = listener.port else { return }
                        let host = "\(network.address):\(port.rawValue)"
                        self.host = host
                        self.state.qrURL = URL(string: "http://\(host)/m/\(token)")
                    case .failed, .waiting:
                        self.stop(error: L10n.t("Could not start local phone sharing. Check Local Network access."))
                    default:
                        break
                    }
                }
            }
            listener.start(queue: queue)
            let expires = clock.now.advanced(by: .seconds(120))
            lifetime = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard let self, self.generation == id else { return }
                    if let client = self.client {
                        if client.events == nil, self.fileStreams.isEmpty,
                           self.uploadConnection == nil, self.preparation == nil,
                           client.contact.duration(to: self.clock.now) >= .seconds(60) {
                            self.stop()
                            return
                        }
                    } else if self.clock.now >= expires {
                        self.stop(error: L10n.t("The pairing code expired. Open a new QR code."))
                        return
                    }
                }
            }
        } catch {
            stop(error: L10n.t("Could not start local phone sharing. Check Local Network access."))
        }
    }

    func stopPairing() {
        if state.pairing { stop() }
    }

    func stop(error: String? = nil) {
        generation = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        host = nil
        pairingToken = nil
        client = nil
        lifetime?.cancel()
        lifetime = nil
        preparation?.cancel()
        preparation = nil
        if let upload, upload.state == .waiting || upload.state == .accepted || upload.state == .receiving {
            cancel(upload.id)
        }
        upload = nil
        uploadConnection = nil
        destination = nil
        uploadTimer?.cancel()
        uploadTimer = nil
        for request in requests.values {
            request.task.cancel()
            request.socket.close()
        }
        requests.removeAll()
        fileStreams.removeAll()
        let oldDownloads = downloads
        downloads.removeAll()
        Task.detached { for file in oldDownloads { file.removeArchive() } }
        state = MobileShareState(error: error)
    }

    func send(_ urls: [URL]) {
        guard client != nil, !urls.isEmpty, preparation == nil else { return }
        guard downloads.count < 16 else {
            state.error = L10n.t("Reconnect your phone to share more files.")
            return
        }
        let id = generation
        state.error = nil
        state.preparing = true
        let work = Task.detached(priority: .userInitiated) { try MobileDownload(urls: urls) }
        preparation = work
        Task { [weak self] in
            do {
                let download = try await work.value
                guard let self, self.generation == id else {
                    Task.detached { download.removeArchive() }
                    return
                }
                self.downloads.append(download)
            } catch {
                guard let self, self.generation == id else { return }
                self.state.error = error.localizedDescription
            }
            guard let self, self.generation == id else { return }
            self.preparation = nil
            self.state.preparing = false
        }
    }

    func approve(_ id: UUID, at directory: URL, remember: Bool = false) {
        guard upload?.id == id, upload?.state == .waiting else { return }
        if remember { client?.trustedDestination = directory }
        destination = directory
        upload?.state = .accepted
        armUploadTimeout(id)
    }

    func decline(_ id: UUID) {
        guard upload?.id == id, upload?.state == .waiting else { return }
        upload?.state = .declined
        uploadTimer?.cancel()
        owner?.finishIncomingReceive(id, result: .failure(LANError.declined))
    }

    func cancel(_ id: UUID) {
        guard upload?.id == id else { return }
        uploadTimer?.cancel()
        destination = nil
        switch upload?.state {
        case .receiving:
            if let connection = uploadConnection, let request = requests[connection] {
                request.task.cancel()
                request.socket.close()
            }
        case .waiting, .accepted:
            upload?.state = .failed
            owner?.finishIncomingReceive(id, result: .failure(CancellationError()))
        default:
            break
        }
    }

    private func armUploadTimeout(_ id: UUID) {
        uploadTimer?.cancel()
        uploadTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(LANTransfer.approvalSeconds)) } catch { return }
            guard let self, self.upload?.id == id,
                  self.upload?.state == .waiting || self.upload?.state == .accepted else { return }
            self.destination = nil
            self.upload?.state = .failed
            self.owner?.finishIncomingReceive(id, result: .failure(LANError.timedOut))
        }
    }

    private func handleConnection(_ connection: NWConnection, address: Data) {
        let id = UUID()
        let socket = MobileHTTPSocket(connection)
        let generation = self.generation
        connection.start(queue: queue)
        let task = Task { [weak self] in
            defer {
                // The final HTTP send closes its write side gracefully.
                connection.cancel()
                self?.finishConnection(id, generation: generation)
            }
            do {
                let request = try await socket.request()
                guard let self, self.generation == generation else { return }
                try await self.route(request, on: socket, id: id, address: address)
            } catch let failure as MobileHTTPError {
                try? await socket.response(failure.status)
            } catch {
                // Network and cancellation errors end this connection.
            }
        }
        requests[id] = Request(socket: socket, task: task)
    }

    private func finishConnection(_ id: UUID, generation: UUID?) {
        guard self.generation == generation else { return }
        requests[id] = nil
        fileStreams.remove(id)
        if client?.events == id {
            client?.events = nil
            client?.contact = clock.now
        }
    }

    private func route(_ request: MobileHTTPRequest, on socket: MobileHTTPSocket,
                       id: UUID, address: Data) async throws {
        guard let host, request.headers["host"] == host else { throw MobileHTTPError(403) }
        let origin = "http://\(host)"
        let parts = request.path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        if request.method == "GET" {
            let asset: (String, String)? = switch request.path {
            case "/phone": client?.address == address ? ("MobileTransfer/index.html", "text/html; charset=utf-8") : nil
            case "/mobile/app.js": ("MobileTransfer/app.js", "text/javascript; charset=utf-8")
            case "/mobile/style.css": ("MobileTransfer/style.css", "text/css; charset=utf-8")
            case "/mobile/logo.png": ("AppLogoUI.png", "image/png")
            default: parts.count == 2 && parts[0] == "m" && String(parts[1]) == pairingToken
                ? ("MobileTransfer/index.html", "text/html; charset=utf-8") : nil
            }
            if let asset {
                try await serveAsset(asset, host: host, on: socket)
                return
            }
        }
        if parts.count == 2, parts[0] == "m", request.method == "POST" {
            let presentedToken = String(parts[1])
            guard request.headers["origin"] == origin, presentedToken == pairingToken else { throw MobileHTTPError(403) }
            let body: ConnectBody = try await readJSON(request, on: socket)
            // The same pairing URL might have been opened twice before either POST completed.
            guard self.host == host, presentedToken == pairingToken else { throw MobileHTTPError(403) }
            guard LANIdentity.isValidName(body.name) else { throw MobileHTTPError(400) }
            let token = try Self.makeToken()
            pairingToken = nil
            client = Client(token: token, address: address, contact: clock.now, events: nil)
            state = MobileShareState(peerName: body.name)
            try await respondJSON(["session": token], status: 201, on: socket)
            return
        }

        guard parts.count >= 3, parts[0] == "s", let client,
              parts[1] == client.token, client.address == address else { throw MobileHTTPError(404) }
        if parts.count == 4, (request.method == "GET" || request.method == "HEAD"),
           parts[2] == "download" || parts[2] == "preview",
           let fileID = UUID(uuidString: String(parts[3])),
           let file = downloads.first(where: { $0.listing.id == fileID }) {
            let inline = parts[2] == "preview"
            guard !inline || file.listing.image else { throw MobileHTTPError(404) }
            guard fileStreams.count < 6 else { throw MobileHTTPError(503) }
            fileStreams.insert(id)
            self.client?.contact = clock.now
            try await file.serve(request, on: socket, inline: inline)
            if self.client?.token == client.token { self.client?.contact = clock.now }
            return
        }

        guard request.headers["origin"] == origin else { throw MobileHTTPError(403) }
        self.client?.contact = clock.now
        switch (request.method, parts[2], parts.count) {
        case ("GET", "events", 3):
            guard let key = request.webSocketKey else { throw MobileHTTPError(400) }
            if let oldID = client.events { requests[oldID]?.socket.close() }
            self.client?.events = id
            try await socket.upgrade(key: key)
            await serveEvents(on: socket, id: id)
        case ("POST", "offer", 3):
            let body: OfferBody = try await readJSON(request, on: socket)
            guard self.client?.token == client.token else { throw MobileHTTPError(403) }
            guard body.size <= UInt64(Int64.max),
                  (try? LANTransfer.singleFileManifest(name: body.name, size: body.size)) != nil else {
                throw MobileHTTPError(400)
            }
            guard upload?.state != .waiting, upload?.state != .accepted, upload?.state != .receiving,
                  let name = state.peerName, let owner else { throw MobileHTTPError(409) }
            let uploadID = UUID()
            let automatic = self.client?.trustedDestination.flatMap(LANStaging.availableDestination)
            guard owner.beginMobileReceive(uploadID, name: body.name, size: body.size, peerName: name,
                                           autoDestination: automatic) else { throw MobileHTTPError(409) }
            upload = Upload(id: uploadID, name: body.name, size: body.size, state: .waiting)
            if let automatic { approve(uploadID, at: automatic) } else { armUploadTimeout(uploadID) }
            try await respondJSON(["id": uploadID], status: 201, on: socket)
        case ("PUT", "upload", 4):
            guard let upload, upload.state == .accepted,
                  UUID(uuidString: String(parts[3])) == upload.id,
                  let destination, let task = requests[id]?.task else { throw MobileHTTPError(409) }
            guard request.headers["content-type"] == "application/octet-stream" else { throw MobileHTTPError(415) }
            guard request.length == upload.size else { throw MobileHTTPError(400) }
            self.upload?.state = .receiving
            self.destination = nil
            uploadConnection = id
            uploadTimer?.cancel()
            owner?.attachMobileUpload(upload.id, task: task)
            do {
                try await socket.acceptBody(for: request)
                let manifest = try LANTransfer.singleFileManifest(name: upload.name, size: upload.size)
                let delivered = try await MobileUploadFile.receive(manifest, at: destination, from: socket) { [weak self] bytes in
                    await self?.owner?.progressIncomingReceive(upload.id, bytes: bytes, total: upload.size)
                }
                finishUpload(upload.id, result: .success(delivered))
            } catch {
                finishUpload(upload.id, result: .failure(Task.isCancelled ? CancellationError() : error))
                throw MobileHTTPError(500)
            }
            try await socket.response(204)
        case ("DELETE", "upload", 4):
            guard let upload, UUID(uuidString: String(parts[3])) == upload.id else { throw MobileHTTPError(404) }
            cancel(upload.id)
            try await socket.response(204)
        case ("POST", "notes", 3):
            let body: NoteBody = try await readJSON(request, on: socket, maxSize: 24_576)
            guard self.client?.token == client.token,
                  let name = state.peerName, let owner else { throw MobileHTTPError(403) }
            do {
                let note = try owner.addMobileNote(body.text, authorName: name)
                try await respondJSON(note, status: 201, on: socket)
            } catch LANNotesError.noteLimitReached {
                throw MobileHTTPError(409)
            } catch {
                throw MobileHTTPError(400)
            }
        case ("DELETE", "notes", 4):
            guard let noteID = LANNotesPolicy.normalizedNoteID(String(parts[3])) else {
                throw MobileHTTPError(400)
            }
            _ = owner?.deleteMobileNote(id: noteID)
            try await socket.response(204)
        case ("POST", "disconnect", 3):
            // A failing response should still revoke the session.
            defer { if self.client?.token == client.token { stop() } }
            try await socket.response(204)
        default:
            throw MobileHTTPError(404)
        }
    }

    private func finishUpload(_ id: UUID, result: Result<URL, Error>) {
        if upload?.id == id {
            uploadConnection = nil
            switch result {
            case .success: upload?.state = .completed
            case .failure: upload?.state = .failed
            }
        }
        owner?.finishIncomingReceive(id, result: result)
    }

    private func serveAsset(_ asset: (String, String), host: String, on socket: MobileHTTPSocket) async throws {
        guard let directory = Bundle.main.resourceURL,
              let data = try? Data(contentsOf: directory.appendingPathComponent(asset.0)) else {
            throw MobileHTTPError(500)
        }
        let csp = "default-src 'none'; script-src 'self'; style-src 'self'; " +
            "connect-src 'self' ws://\(host); img-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'"
        try await socket.response(200, headers: ["Content-Type": asset.1, "Content-Security-Policy": csp], body: data)
    }

    private func serveEvents(on socket: MobileHTTPSocket, id: UUID) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                var previous: Snapshot?
                let clock = ContinuousClock()
                var ping = clock.now.advanced(by: .seconds(15))
                do {
                    while let current = await self?.snapshot(for: id), !Task.isCancelled {
                        if current != previous {
                            try await socket.webSocketFrame(1, JSONEncoder().encode(current))
                            previous = current
                        }
                        if clock.now >= ping {
                            try await socket.webSocketFrame(9)
                            ping = clock.now.advanced(by: .seconds(15))
                        }
                        try await Task.sleep(for: .milliseconds(300))
                    }
                } catch { }
            }
            group.addTask {
                do {
                    while !Task.isCancelled {
                        let frame = try await socket.readWebSocketControl()
                        if frame.opcode == 8 {
                            try await socket.webSocketFrame(8, frame.data)
                            return
                        }
                        if frame.opcode == 9 { try await socket.webSocketFrame(10, frame.data) }
                    }
                } catch { }
            }
            _ = await group.next()
            group.cancelAll()
            socket.close()
        }
    }

    private func snapshot(for id: UUID) -> Snapshot? {
        guard client?.events == id else { return nil }
        return Snapshot(downloads: downloads.map(\.listing), upload: upload, notes: owner?.notes ?? [])
    }

    private func readJSON<T: Decodable>(_ request: MobileHTTPRequest, on socket: MobileHTTPSocket,
                                        maxSize: UInt64 = 4096) async throws -> T {
        guard request.headers["content-type"]?.split(separator: ";").first == "application/json" else {
            throw MobileHTTPError(415)
        }
        guard let size = request.length, (1...maxSize).contains(size) else { throw MobileHTTPError(413) }
        try await socket.acceptBody(for: request)
        let data = try await socket.readExactly(Int(size))
        guard let output = try? JSONDecoder().decode(T.self, from: data) else { throw MobileHTTPError(400) }
        return output
    }

    private func respondJSON(_ value: some Encodable, status: Int, on socket: MobileHTTPSocket) async throws {
        try await socket.response(status, headers: ["Content-Type": "application/json"],
                                  body: JSONEncoder().encode(value))
    }

    private static func makeToken() throws -> String {
        var buffer = [UInt8](repeating: 0, count: 16)
        let status = buffer.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw MobileHTTPError(500) }
        return P2PCrypto.base64UrlEncode(Data(buffer))
    }
}
