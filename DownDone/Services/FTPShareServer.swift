import Darwin
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

struct FTPShareState: Equatable {
    var starting = false
    var settings: Settings?
    var error: String?
    var latestPhoto: FTPPhotoPreview?

    struct Settings: Equatable, Sendable {
        let host: String
        let port: UInt16
        let username: String
        var password: String
        var destination: URL
    }
}

struct FTPPhotoPreview: Equatable, Sendable {
    let id: UUID
    let name: String
    let image: CGImage

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    static func isJPEGName(_ url: URL) -> Bool {
        ["jpg", "jpeg"].contains(url.pathExtension.lowercased())
    }
}

private actor FTPPhotoPreviewLoader {
    private let fileLimit = 64 * 1024 * 1024
    private let pixelLimit = 70_000_000

    func load(id: UUID, url: URL) -> FTPPhotoPreview? {
        // The delivered file may have been moved or replaced by a local process.
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...Int64(fileLimit)).contains(info.st_size),
              let data = try? file.read(upToCount: fileLimit + 1),
              data.count == Int(info.st_size), data.suffix(2).elementsEqual([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(data as CFData, [
                  kCGImageSourceShouldCache: false
              ] as CFDictionary),
              let type = CGImageSourceGetType(source), type as String == UTType.jpeg.identifier,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0,
              width <= pixelLimit / height,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1280
              ] as CFDictionary) else { return nil }
        return FTPPhotoPreview(id: id, name: url.lastPathComponent, image: thumbnail)
    }
}

@MainActor
private final class FTPClientSession {
    var task: Task<Void, Never>?
    var uploading = false
    var retired = false
}

@MainActor
final class FTPShareServer {
    fileprivate nonisolated static let queue = DispatchQueue(label: "DownDone.FTP")
    private static let port: UInt16 = 2121
    private static let passwordID = UUID(uuidString: "3CB02668-A215-48B3-A5C1-945ED86C1EF3")!
    private let secrets: any SecretStore
    private weak var owner: LANShareManager?
    private var listener: NWListener?
    private var generation: UUID?
    private var sessions: [UUID: FTPClientSession] = [:]
    private var attempts = LANShareManager.AttemptLimiter<Data>()
    private let clock = ContinuousClock()
    private let previewLoader = FTPPhotoPreviewLoader()
    private var pendingPhotos: [(id: UUID, url: URL)] = []
    private var previewTask: Task<Void, Never>?
    private var state = FTPShareState() {
        didSet { owner?.updateFTPState(state) }
    }

    init(owner: LANShareManager, secrets: any SecretStore = KeychainStore(service: "com.denbych.DownDone.ftp")) {
        self.owner = owner
        self.secrets = secrets
    }

    nonisolated static func isValidPassword(_ password: String) -> Bool {
        (6...64).contains(password.utf8.count) && password.utf8.allSatisfy { (33...126).contains($0) }
    }

    private func savedPassword() throws -> String {
        if let password = try secrets.readToken(for: Self.passwordID) { return password }
        let password = String(Int.random(in: 100_000...999_999))
        try secrets.saveToken(password, for: Self.passwordID)
        return password
    }

    func setPassword(_ password: String) throws {
        guard Self.isValidPassword(password) else { throw SettingsError.invalidPassword }
        try secrets.saveToken(password, for: Self.passwordID)
        guard let settings = state.settings, settings.password != password else { return }
        state.settings?.password = password
        attempts = LANShareManager.AttemptLimiter<Data>()
        for session in sessions.values {
            session.retired = true
            if !session.uploading { session.task?.cancel() }
        }
    }

    func setDestination(_ destination: URL) throws {
        guard state.settings != nil, !state.starting else { throw LANError.disconnected }
        guard LANStaging.availableDestination(destination) != nil else { throw SettingsError.unwritableFolder }
        state.settings?.destination = destination.resolvingSymlinksInPath()
    }

    private enum SettingsError: LocalizedError {
        case invalidPassword, unwritableFolder

        var errorDescription: String? {
            switch self {
            case .invalidPassword: L10n.t("Use 6–64 ASCII characters without spaces.")
            case .unwritableFolder: L10n.t("Choose a writable folder for FTP uploads.")
            }
        }
    }

    func start(destination: URL) {
        guard listener == nil else { return }
        guard let network = LANIPv4Interface.preferred() else {
            state = .init(error: L10n.t("Connect to a local network to start FTP."))
            return
        }
        guard LANStaging.availableDestination(destination) != nil else {
            state = .init(error: SettingsError.unwritableFolder.localizedDescription)
            return
        }
        do {
            let password = try savedPassword()
            let port = NWEndpoint.Port(rawValue: Self.port)!
            let listener = try NWListener(using: FTPSession.parameters(host: network.address, port: port))
            let id = UUID()
            let settings = FTPShareState.Settings(
                host: "\(network.address)", port: Self.port, username: "downdone",
                password: password,
                destination: destination.resolvingSymlinksInPath()
            )
            generation = id
            self.listener = listener
            state = .init(starting: true, settings: settings)
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, self.generation == id, self.sessions.count < 4,
                          let settings = self.state.settings,
                          let peer = LANShareManager.sourceAddress(connection.endpoint),
                          LANShareManager.sameLANSubnet(
                            local: network.address.rawValue, remote: peer, mask: network.mask
                          ) else {
                        connection.forceCancel()
                        return
                    }
                    self.accept(connection, from: peer, local: network.address, settings: settings, generation: id)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.generation == id else { return }
                    switch state {
                    case .ready: self.state.starting = false
                    case .waiting, .failed:
                        self.stop(error: L10n.t("Could not start FTP. Check Local Network access and that port 2121 is free."))
                    default: break
                    }
                }
            }
            listener.start(queue: Self.queue)
        } catch {
            stop(error: error.localizedDescription)
        }
    }

    func stop(error: String? = nil) {
        generation = nil
        listener?.cancel()
        listener = nil
        for session in sessions.values { session.task?.cancel() }
        previewTask?.cancel()
        previewTask = nil
        pendingPhotos.removeAll()
        state = .init(error: error)
    }

    private func accept(_ connection: NWConnection, from peer: Data, local: IPv4Address,
                        settings: FTPShareState.Settings, generation: UUID) {
        let id = UUID()
        let client = FTPClientSession()
        sessions[id] = client
        let session = FTPSession(control: FTPSocket(connection), local: local, peer: peer,
                                 username: settings.username, password: settings.password, client: client)
        client.task = Task { [weak self] in
            await session.run(
                login: { [weak self] matches in
                    guard let self, self.generation == generation, !client.retired,
                          self.attempts.admit(peer, now: self.clock.now) else { return false }
                    if matches { self.attempts.reset(peer) }
                    return true
                },
                begin: { [weak self] transferID, name in
                    guard let self, self.generation == generation, !client.retired,
                          let task = client.task, let owner = self.owner,
                          let destination = self.state.settings?.destination,
                          owner.beginFTPReceive(transferID, name: name, at: destination, task: task)
                    else { return nil }
                    client.uploading = true
                    return destination
                },
                progress: { [weak self] transferID, bytes, total in
                    self?.owner?.progressIncomingReceive(transferID, bytes: bytes, total: total)
                },
                finish: { [weak self] transferID, result in
                    guard let self else { return }
                    self.owner?.finishIncomingReceive(transferID, result: result)
                    if case .success(let url) = result, FTPPhotoPreview.isJPEGName(url) {
                        self.queueLatestPhoto(transferID, url: url, generation: generation)
                    }
                }
            )
            client.task = nil
            self?.sessions.removeValue(forKey: id)
        }
    }

    private func queueLatestPhoto(_ id: UUID, url: URL, generation: UUID) {
        guard self.generation == generation else { return }
        // Keep the camera moving during a burst. Older frames can be skipped
        // when thumbnail generation cannot keep up with incoming transfers.
        if pendingPhotos.count == 4 { pendingPhotos.removeFirst() }
        pendingPhotos.append((id, url))
        guard previewTask == nil else { return }
        previewTask = Task { [weak self] in
            await self?.loadQueuedPhotos(generation: generation)
        }
    }

    private func loadQueuedPhotos(generation: UUID) async {
        while self.generation == generation, !pendingPhotos.isEmpty {
            let candidate = pendingPhotos.removeFirst()
            let thumbnail = await previewLoader.load(id: candidate.id, url: candidate.url)
            guard self.generation == generation else { return }
            if let thumbnail { state.latestPhoto = thumbnail }
        }
        previewTask = nil
    }
}

private struct FTPSession: Sendable {
    typealias Login = @MainActor @Sendable (Bool) -> Bool
    typealias Begin = @MainActor @Sendable (UUID, String) -> URL?
    typealias Progress = @MainActor @Sendable (UUID, UInt64, UInt64) -> Void
    typealias Finish = @MainActor @Sendable (UUID, Result<URL, Error>) -> Void

    let control: FTPSocket
    let local: IPv4Address
    let peer: Data
    let username: String
    let password: String
    let client: FTPClientSession

    static func parameters(host: IPv4Address, port: NWEndpoint.Port) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.preferNoProxies = true
        params.acceptLocalOnly = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(host), port: port)
        return params
    }

    func run(login: Login, begin: Begin, progress: Progress, finish: Finish) async {
        control.start()
        defer { control.close() }
        do {
            try await serve(login: login, begin: begin, progress: progress, finish: finish)
        } catch { /* The control socket is closed when the session ends. */ }
    }

    private func serve(login: Login, begin: Begin, progress: Progress, finish: Finish) async throws {
        var buffer = Data()
        var validUser = false
        var authenticated = false
        var failures = 0
        var data: FTPEndpoint?
        defer { data?.close() }

        try await control.reply("220 DownDone FTP ready")
        while !Task.isCancelled, await !client.retired {
            let line = try await readCommand(buffer: &buffer)
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            let verb = parts.first?.uppercased() ?? ""
            let argument = parts.count == 2 ? String(parts[1]) : ""
            let reply: String
            switch verb {
            case "QUIT":
                try await control.reply("221 Goodbye", final: true)
                return
            case "USER":
                data?.close()
                data = nil
                authenticated = false
                validUser = argument.lowercased() == username
                reply = "331 Password required"
            case "PASS":
                let matches = validUser && passwordMatches(argument)
                guard await login(matches) else {
                    try await control.reply("421 Too many login attempts. Try again later.", final: true)
                    return
                }
                authenticated = matches
                if authenticated {
                    reply = "230 Logged in"
                } else {
                    data?.close()
                    data = nil
                    failures += 1
                    try await Task.sleep(for: .seconds(1))
                    if failures == 3 {
                        try await control.reply("421 Too many login attempts", final: true)
                        return
                    }
                    reply = "530 Login incorrect"
                }
            case "SYST": reply = "215 UNIX Type: L8"
            case "FEAT": reply = "211-Features\r\n EPSV\r\n EPRT\r\n UTF8\r\n211 End"
            case "NOOP": reply = "200 OK"
            case "AUTH": reply = "502 TLS unavailable"
            case "OPTS" where argument.uppercased() == "UTF8 ON": reply = "200 UTF-8 enabled"
            case _ where !authenticated: reply = "530 Log in first"
            case "PWD", "XPWD": reply = "257 \"/\""
            case "CWD" where ["/", "."].contains(argument),
                 "XCWD" where ["/", "."].contains(argument),
                 "CDUP", "XCUP": reply = "250 Directory changed"
            case "TYPE" where ["I", "A", "L 8"].contains(argument.uppercased()): reply = "200 Type accepted"
            case "MODE" where argument.uppercased() == "S": reply = "200 Stream mode"
            case "STRU" where argument.uppercased() == "F": reply = "200 File structure"
            case "CWD", "XCWD", "SIZE", "MDTM": reply = "550 File or directory unavailable"
            case "PASV", "EPSV":
                data?.close()
                data = nil
                if verb == "EPSV", !["", "1"].contains(argument) {
                    reply = "522 Use IPv4 (1)"
                } else if let passive = try? await FTPPassiveListener.open(local: local, peer: peer) {
                    data = .passive(passive)
                    let port = passive.port
                    reply = verb == "EPSV"
                        ? "229 Entering Extended Passive Mode (|||\(port)|)"
                        : "227 Entering Passive Mode (\(local.rawValue.map(String.init).joined(separator: ",")),\(port / 256),\(port % 256))"
                } else {
                    reply = "425 Could not listen for data"
                }
            case "PORT", "EPRT":
                data?.close()
                data = activePort(verb: verb, argument: argument).map(FTPEndpoint.active)
                reply = data == nil ? "501 Invalid data endpoint" : "200 Data port accepted"
            case "ABOR":
                data?.close()
                data = nil
                reply = "225 No transfer in progress"
            case "STOR", "LIST", "NLST":
                let manifest: P2PManifest?
                if verb == "STOR" {
                    let name = argument.hasPrefix("/") ? String(argument.dropFirst()) : argument
                    guard let valid = try? LANTransfer.singleFileManifest(name: name, size: 0) else {
                        try await control.reply("553 Invalid upload name")
                        continue
                    }
                    manifest = valid
                } else {
                    manifest = nil
                }
                guard let endpoint = data else {
                    try await control.reply("425 Set a data endpoint first")
                    continue
                }
                data = nil
                reply = try await transfer(endpoint, manifest: manifest, begin: begin, progress: progress, finish: finish)
            default: reply = "502 Command not supported"
            }
            try await control.reply(reply)
            await finishCommand()
        }
    }

    @MainActor
    private func finishCommand() { client.uploading = false }

    private func readCommand(buffer: inout Data) async throws -> String {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(180))
        while true {
            if let newline = buffer.firstIndex(of: 10) {
                let line = buffer[..<newline]
                guard line.count <= 1022, line.last == 13,
                      let string = String(data: line.dropLast(), encoding: .utf8) else {
                    throw LANError.protocolViolation
                }
                buffer.removeFirst(line.count + 1)
                return string
            }
            guard buffer.count < 1024 else { throw LANError.protocolViolation }
            guard let chunk = try await control.read(maximum: 1024, timeout: clock.now.duration(to: deadline)) else {
                throw LANError.disconnected
            }
            buffer.append(chunk)
        }
    }

    private func passwordMatches(_ argument: String) -> Bool {
        argument.utf8.count == password.utf8.count &&
            zip(argument.utf8, password.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func activePort(verb: String, argument: String) -> NWEndpoint.Port? {
        let address: Data
        let port: UInt16
        if verb == "PORT" {
            let fields = argument.split(separator: ",", omittingEmptySubsequences: false)
            let values = fields.compactMap { UInt8($0) }
            guard fields.count == 6, values.count == 6 else { return nil }
            address = Data(values.prefix(4))
            port = UInt16(values[4]) * 256 + UInt16(values[5])
        } else {
            guard let delimiter = argument.first, delimiter.isASCII, !delimiter.isWhitespace else { return nil }
            let fields = argument.split(separator: delimiter, omittingEmptySubsequences: false)
            guard fields.count == 5, fields[0].isEmpty, fields[1] == "1", fields[4].isEmpty,
                  let ip = IPv4Address(String(fields[2])), let value = UInt16(fields[3]) else { return nil }
            address = ip.rawValue
            port = value
        }
        guard address == peer, port >= 1024 else { return nil }
        return NWEndpoint.Port(rawValue: port)
    }

    private func transfer(_ endpoint: FTPEndpoint, manifest: P2PManifest?,
                          begin: Begin, progress: Progress, finish: Finish) async throws -> String {
        defer { endpoint.close() }
        try await control.reply("150 Opening data connection")
        let socket: FTPSocket
        do {
            socket = try await endpoint.connect(local: local, peer: peer)
        } catch {
            return "425 Could not open data connection"
        }
        defer { socket.close() }
        guard let manifest else {
            try await socket.send(Data(), final: true)
            return "226 Transfer complete"
        }
        let id = UUID()
        try Task.checkCancellation()
        guard let destination = await begin(id, manifest.shareName) else { return "451 Receiver unavailable" }
        do {
            let path = try await receive(manifest, at: destination, from: socket, id: id, progress: progress)
            await finish(id, .success(path))
            return "226 Transfer complete"
        } catch {
            await finish(id, .failure(error))
            if error is CancellationError || error is NWError || (error as? LANError) == .timedOut {
                return "426 Transfer interrupted"
            }
            return "451 Could not save upload"
        }
    }

    private func receive(_ placeholder: P2PManifest, at destination: URL, from socket: FTPSocket, id: UUID,
                         progress: Progress) async throws -> URL {
        let staging = try LANStaging(destination: destination, totalBytes: 0)
        let fd = try staging.createFile(placeholder.files[0])
        defer { close(fd) }
        var bytes: UInt64 = 0
        let clock = ContinuousClock()
        var last = clock.now
        await progress(id, 0, 0)
        while let chunk = try await socket.read(maximum: 128 * 1024, timeout: .seconds(60)) {
            try Task.checkCancellation()
            guard bytes <= UInt64(Int64.max) - UInt64(chunk.count) else { throw LANError.protocolViolation }
            try LANStaging.write(chunk, to: fd)
            bytes += UInt64(chunk.count)
            if last.duration(to: clock.now) >= .milliseconds(150) {
                await progress(id, bytes, 0)
                last = clock.now
            }
        }
        socket.close()
        try LANStaging.sync(fd)
        try Task.checkCancellation()
        let manifest = try LANTransfer.singleFileManifest(name: placeholder.shareName, size: bytes)
        let path = try staging.publish(manifest)
        await progress(id, bytes, bytes)
        return path
    }
}

private enum FTPEndpoint: Sendable {
    case passive(FTPPassiveListener)
    case active(NWEndpoint.Port)

    func close() {
        if case .passive(let passive) = self { passive.close() }
    }

    func connect(local: IPv4Address, peer: Data) async throws -> FTPSocket {
        switch self {
        case .passive(let passive):
            let socket = FTPSocket(try await passive.accept())
            socket.start()
            return socket
        case .active(let port):
            guard let address = IPv4Address(peer) else { throw LANError.protocolViolation }
            let params = FTPSession.parameters(host: local, port: .any)
            let connection = NWConnection(host: .ipv4(address), port: port, using: params)
            let socket = FTPSocket(connection)
            try await socket.connect()
            return socket
        }
    }
}

private struct FTPPassiveListener: Sendable {
    let listener: NWListener
    let port: UInt16
    let pending: AsyncStream<NWConnection>

    static func open(local: IPv4Address, peer: Data) async throws -> Self {
        let listener = try NWListener(using: FTPSession.parameters(host: local, port: .any))
        let states = AsyncStream<NWListener.State>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let connections = AsyncStream<NWConnection>.makeStream(bufferingPolicy: .bufferingOldest(1))
        listener.stateUpdateHandler = { state in
            states.continuation.yield(state)
            switch state {
            case .cancelled, .failed:
                states.continuation.finish()
                connections.continuation.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            guard LANShareManager.sourceAddress(connection.endpoint) == peer,
                  case .enqueued = connections.continuation.yield(connection) else {
                connection.forceCancel()
                return
            }
        }
        listener.start(queue: FTPShareServer.queue)
        do {
            let port = try await ftpTimed(.seconds(20)) {
                for await state in states.stream {
                    switch state {
                    case .ready:
                        if let port = listener.port { return port.rawValue }
                    case .failed(let error), .waiting(let error): throw error
                    default: break
                    }
                }
                throw LANError.disconnected
            }
            return Self(listener: listener, port: port, pending: connections.stream)
        } catch {
            listener.cancel()
            throw error
        }
    }

    func accept() async throws -> NWConnection {
        try await ftpTimed(.seconds(20)) {
            var iterator = pending.makeAsyncIterator()
            guard let connection = await iterator.next() else { throw LANError.disconnected }
            return connection
        }
    }

    func close() { listener.cancel() }
}

private actor FTPSocket {
    private nonisolated let connection: NWConnection
    private var eof = false

    init(_ connection: NWConnection) { self.connection = connection }
    nonisolated func start() { connection.start(queue: FTPShareServer.queue) }
    nonisolated func close() { connection.forceCancel() }

    func connect() async throws {
        let states = AsyncStream<NWConnection.State>.makeStream(bufferingPolicy: .bufferingNewest(1))
        connection.stateUpdateHandler = { state in
            states.continuation.yield(state)
            if case .cancelled = state { states.continuation.finish() }
        }
        start()
        do {
            try await ftpTimed(.seconds(20)) {
                for await state in states.stream {
                    switch state {
                    case .ready: return
                    case .failed(let error), .waiting(let error): throw error
                    default: break
                    }
                }
                throw LANError.disconnected
            }
        } catch {
            close()
            throw error
        }
    }

    func read(maximum: Int, timeout: Duration) async throws -> Data? {
        guard !eof else { return nil }
        let (data, done): (Data?, Bool) = try await io(timeout) { completion in
            self.connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, done, error in
                if let error { completion(.failure(error)) }
                else if let data, !data.isEmpty { completion(.success((data, done))) }
                else if done { completion(.success((nil, true))) }
                else { completion(.failure(LANError.disconnected)) }
            }
        }
        eof = done
        return data
    }

    func reply(_ message: String, final: Bool = false) async throws {
        try await send(Data((message + "\r\n").utf8), final: final)
    }

    func send(_ data: Data, final: Bool) async throws {
        try await io(.seconds(20)) { (completion: @escaping @Sendable (Result<Void, Error>) -> Void) in
            self.connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage,
                                 isComplete: true, completion: .contentProcessed { error in
                if let error { completion(.failure(error)) }
                else { completion(.success(())) }
            })
        }
    }

    private nonisolated func io<T: Sendable>(
        _ timeout: Duration,
        _ startIO: @escaping @Sendable (@escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try await ftpTimed(timeout) {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    startIO { continuation.resume(with: $0) }
                }
            } onCancel: {
                self.close()
            }
        }
    }
}

private func ftpTimed<T: Sendable>(
    _ timeout: Duration, operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try Task.checkCancellation()
    guard timeout > .zero else { throw LANError.timedOut }
    return try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: timeout)
            throw LANError.timedOut
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
