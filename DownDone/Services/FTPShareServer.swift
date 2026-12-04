import Darwin
import Foundation
import Network

struct FTPShareState: Equatable {
    var starting = false
    var settings: Settings?
    var error: String?

    struct Settings: Equatable, Sendable {
        let host: String
        let port: UInt16
        let username: String
        let password: String
        let destination: URL
    }
}

@MainActor
final class FTPShareServer {
    fileprivate nonisolated static let queue = DispatchQueue(label: "DownDone.FTP")
    private static let port: UInt16 = 2121
    private weak var owner: LANShareManager?
    private var listener: NWListener?
    private var generation: UUID?
    private var sessions: [UUID: Task<Void, Never>] = [:]

    init(owner: LANShareManager) { self.owner = owner }

    func start(destination: URL) {
        guard listener == nil else { return }
        guard let network = LANIPv4Interface.preferred() else {
            owner?.updateFTPState(.init(error: L10n.t("Connect to a local network to start FTP.")))
            return
        }
        guard LANStaging.availableDestination(destination) != nil else {
            owner?.updateFTPState(.init(error: L10n.t("Choose a writable folder for FTP uploads.")))
            return
        }
        do {
            let port = NWEndpoint.Port(rawValue: Self.port)!
            let listener = try NWListener(using: FTPSession.parameters(host: network.address, port: port))
            let id = UUID()
            let settings = FTPShareState.Settings(
                host: "\(network.address)", port: Self.port, username: "downdone",
                password: String(UUID().uuidString.suffix(12)).lowercased()
                    + String(UUID().uuidString.suffix(4)).lowercased(),
                destination: destination.resolvingSymlinksInPath()
            )
            generation = id
            self.listener = listener
            owner?.updateFTPState(.init(starting: true))
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, self.generation == id, self.sessions.count < 4,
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
                    case .ready: self.owner?.updateFTPState(.init(settings: settings))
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
        for session in sessions.values { session.cancel() }
        owner?.updateFTPState(.init(error: error))
    }

    private func accept(_ connection: NWConnection, from peer: Data, local: IPv4Address,
                        settings: FTPShareState.Settings, generation: UUID) {
        let id = UUID()
        let session = FTPSession(control: FTPSocket(connection), local: local, peer: peer, settings: settings)
        sessions[id] = Task { [weak self] in
            await session.run(
                begin: { [weak self] transferID, name in
                    guard let self, self.generation == generation, let task = self.sessions[id], let owner = self.owner
                    else { return false }
                    return owner.beginFTPReceive(transferID, name: name, at: settings.destination, task: task)
                },
                progress: { [weak self] transferID, bytes, total in
                    self?.owner?.progressIncomingReceive(transferID, bytes: bytes, total: total)
                },
                finish: { [weak self] transferID, result in
                    self?.owner?.finishIncomingReceive(transferID, result: result)
                }
            )
            self?.sessions.removeValue(forKey: id)
        }
    }
}

private struct FTPSession: Sendable {
    typealias Begin = @MainActor @Sendable (UUID, String) -> Bool
    typealias Progress = @MainActor @Sendable (UUID, UInt64, UInt64) -> Void
    typealias Finish = @MainActor @Sendable (UUID, Result<URL, Error>) -> Void

    let control: FTPSocket
    let local: IPv4Address
    let peer: Data
    let settings: FTPShareState.Settings

    static func parameters(host: IPv4Address, port: NWEndpoint.Port) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.preferNoProxies = true
        params.acceptLocalOnly = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(host), port: port)
        return params
    }

    func run(begin: Begin, progress: Progress, finish: Finish) async {
        control.start()
        defer { control.close() }
        do {
            try await serve(begin: begin, progress: progress, finish: finish)
        } catch { /* The control socket is closed when the session ends. */ }
    }

    private func serve(begin: Begin, progress: Progress, finish: Finish) async throws {
        var buffer = Data()
        var validUser = false
        var authenticated = false
        var failures = 0
        var data: FTPEndpoint?
        defer { data?.close() }

        try await control.reply("220 DownDone FTP ready")
        while !Task.isCancelled {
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
                validUser = argument.lowercased() == settings.username
                reply = "331 Password required"
            case "PASS":
                authenticated = validUser && passwordMatches(argument)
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
        }
    }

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
        argument.utf8.count == settings.password.utf8.count &&
            zip(argument.utf8, settings.password.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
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
        guard await begin(id, manifest.shareName) else { return "451 Receiver unavailable" }
        do {
            let path = try await receive(manifest, from: socket, id: id, progress: progress)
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

    private func receive(_ placeholder: P2PManifest, from socket: FTPSocket, id: UUID,
                         progress: Progress) async throws -> URL {
        let staging = try LANStaging(destination: settings.destination, totalBytes: 0)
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
