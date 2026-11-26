import Foundation
import Network

enum Aria2SafeProxyError: LocalizedError, Equatable {
    case cannotStart(String)
    case invalidRequest
    case unauthorized
    case blocked(String)
    case connectFailed(String)

    var errorDescription: String? {
        switch self {
        case .cannotStart(let details):
            L10n.f("Failed to start local secure proxy. %@", details)
        case .invalidRequest:
            L10n.t("Local proxy received an invalid request.")
        case .unauthorized:
            L10n.t("Local proxy rejected an unauthorized request.")
        case .blocked(let details):
            L10n.f("Local proxy blocked the address. %@", details)
        case .connectFailed(let details):
            L10n.f("Local proxy failed to connect to the server. %@", details)
        }
    }
}

/// Локальный HTTP/HTTPS proxy для процессов загрузки.
/// Слушает 127.0.0.1, требует Basic-авторизацию, проверяет фактический
/// адрес назначения и каждый новый запрос/редирект. Соединение открывается
/// на уже проверенный IP, поэтому DNS rebinding через повторный resolve невозможен.
final class Aria2SafeProxy: @unchecked Sendable {
    struct Credentials: Sendable {
        let user: String
        let password: String

        var authorizationHeader: String {
            let data = Data("\(user):\(password)".utf8)
            return "Basic \(data.base64EncodedString())"
        }
    }

    let credentials: Credentials
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.denbych.DownDone.aria2proxy")
    private let lock = NSLock()
    private let allowLoopbackForTesting: Bool
    private let restrictToStandardPorts: Bool
    private var connections: [UUID: ProxyConnection] = [:]
    private var stopped = false
    private(set) var port: UInt16 = 0

    var proxyURL: String {
        "http://\(credentials.user):\(credentials.password)@127.0.0.1:\(port)"
    }

    private init(
        listener: NWListener,
        credentials: Credentials,
        allowLoopbackForTesting: Bool,
        restrictToStandardPorts: Bool
    ) {
        self.listener = listener
        self.credentials = credentials
        self.allowLoopbackForTesting = allowLoopbackForTesting
        self.restrictToStandardPorts = restrictToStandardPorts
    }

    static func start(
        allowLoopbackForTesting: Bool = false,
        restrictToStandardPorts: Bool = false
    ) async throws -> Aria2SafeProxy {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw Aria2SafeProxyError.cannotStart(error.localizedDescription)
        }

        let credentials = Credentials(
            user: "yd-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))",
            password: UUID().uuidString.replacingOccurrences(of: "-", with: "")
                + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        )
        let proxy = Aria2SafeProxy(
            listener: listener,
            credentials: credentials,
            allowLoopbackForTesting: allowLoopbackForTesting,
            restrictToStandardPorts: restrictToStandardPorts
        )
        do {
            proxy.port = try await withTaskCancellationHandler {
                try await proxy.startListening()
            } onCancel: {
                proxy.stop()
            }
            try Task.checkCancellation()
            return proxy
        } catch {
            proxy.stop()
            try Task.checkCancellation()
            throw error
        }
    }

    func stop() {
        listener.cancel()
        lock.lock()
        stopped = true
        let active = connections.values
        connections.removeAll()
        lock.unlock()
        for connection in active {
            connection.close()
        }
    }

    fileprivate func remove(_ id: UUID) {
        lock.lock()
        connections.removeValue(forKey: id)
        lock.unlock()
    }

    fileprivate func validatedAddress(for host: String, port: UInt16, standardPort: UInt16) async throws -> String {
        guard port != 0, !restrictToStandardPorts || port == standardPort else {
            throw Aria2SafeProxyError.invalidRequest
        }
        do {
            return try await HTTPURLPolicy.validatedAddress(
                for: host,
                allowLoopbackForTesting: allowLoopbackForTesting
            )
        } catch {
            throw Aria2SafeProxyError.blocked(error.localizedDescription)
        }
    }

    private func startListening() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let box = ProxyContinuationBox(continuation: continuation)
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    if let port = listener?.port?.rawValue {
                        box.resume(returning: port)
                    } else {
                        box.resume(throwing: Aria2SafeProxyError.cannotStart(L10n.t("port not allocated")))
                    }
                case .failed(let error):
                    box.resume(throwing: Aria2SafeProxyError.cannotStart(error.localizedDescription))
                case .cancelled:
                    box.resume(throwing: Aria2SafeProxyError.cannotStart(L10n.t("listener cancelled")))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                let id = UUID()
                let proxyConnection = ProxyConnection(
                    id: id,
                    connection: connection,
                    proxy: self
                )
                let accepted = self.lock.withLock {
                    guard !self.stopped else { return false }
                    self.connections[id] = proxyConnection
                    return true
                }
                guard accepted else {
                    connection.cancel()
                    return
                }
                proxyConnection.start(on: self.queue)
            }
            listener.start(queue: queue)
        }
    }
}

private final class ProxyContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: UInt16) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}

private final class ProxyConnection: @unchecked Sendable {
    private let id: UUID
    private let client: NWConnection
    private weak var proxy: Aria2SafeProxy?
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var headerBuffer = Data()
    private var upstream: NWConnection?
    private var closed = false
    private var isTunnel = false
    private var clientReadClosed = false
    private var upstreamReadClosed = false

    init(id: UUID, connection: NWConnection, proxy: Aria2SafeProxy) {
        self.id = id
        self.client = connection
        self.proxy = proxy
        self.queue = DispatchQueue(label: "com.denbych.DownDone.aria2proxy.connection")
    }

    func start(on _: DispatchQueue) {
        // Each connection uses its own serial queue to keep reads ordered.
        client.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
        }
        client.start(queue: self.queue)
        readClientHeader()
    }

    func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let upstream = self.upstream
        lock.unlock()
        client.cancel()
        upstream?.cancel()
        proxy?.remove(id)
    }

    private func readClientHeader() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.headerBuffer.append(data)
            }
            if let range = self.headerBuffer.range(of: Data("\r\n\r\n".utf8)) {
                let header = Data(self.headerBuffer[..<range.lowerBound])
                let leftover = Data(self.headerBuffer[range.upperBound...])
                self.headerBuffer.removeAll(keepingCapacity: false)
                Task {
                    await self.handle(header: header, leftover: leftover)
                }
                return
            }
            if self.headerBuffer.count > 64 * 1024 || isComplete || error != nil {
                self.close()
                return
            }
            self.readClientHeader()
        }
    }

    private func handle(header: Data, leftover: Data) async {
        guard let request = ProxyRequest(header: header) else {
            send(status: 400, reason: "Bad Request")
            return
        }
        guard request.isAuthorized(using: proxy?.credentials) else {
            send(
                status: 407,
                reason: "Proxy Authentication Required",
                extraHeaders: ["Proxy-Authenticate": "Basic realm=\"DownDone\""]
            )
            return
        }
        guard let proxy else {
            close()
            return
        }

        do {
            if request.method == "CONNECT" {
                try await openTunnel(target: request.target, leftover: leftover, proxy: proxy)
            } else {
                try await forwardHTTP(request: request, leftover: leftover, proxy: proxy)
            }
        } catch {
            send(status: 502, reason: "Bad Gateway")
        }
    }

    private func forwardHTTP(request: ProxyRequest, leftover: Data, proxy: Aria2SafeProxy) async throws {
        guard request.method == "GET" || request.method == "HEAD",
              let url = URL(string: request.target),
              url.scheme?.lowercased() == "http",
              let host = url.host, url.user == nil, url.password == nil,
              let port = UInt16(exactly: url.port ?? 80),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw Aria2SafeProxyError.invalidRequest
        }

        let ip = try await proxy.validatedAddress(for: host, port: port, standardPort: 80)
        let upstream = try await openUpstream(ip: ip, port: port)

        var path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery {
            path += "?" + query
        }

        var forwardedHeaders = request.headers.filter {
            $0.key != "proxy-authorization" && $0.key != "proxy-connection"
        }
        if !forwardedHeaders.keys.contains("host") {
            forwardedHeaders["host"] = url.port.map { "\(host):\($0)" } ?? host
        }
        forwardedHeaders["connection"] = "close"

        var output = Data("\(request.method) \(path) HTTP/1.1\r\n".utf8)
        for (key, value) in forwardedHeaders {
            output.append(Data("\(key): \(value)\r\n".utf8))
        }
        output.append(Data("\r\n".utf8))
        output.append(leftover)
        try await sendToUpstream(output, upstream: upstream)
        relayUpstreamToClient(upstream: upstream)
    }

    private func openTunnel(target: String, leftover: Data, proxy: Aria2SafeProxy) async throws {
        guard let hostPort = HostPort(target) else {
            throw Aria2SafeProxyError.invalidRequest
        }
        let ip = try await proxy.validatedAddress(for: hostPort.host, port: hostPort.port, standardPort: 443)
        let upstream = try await openUpstream(ip: ip, port: hostPort.port)
        markTunnel()
        sendRaw(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        if !leftover.isEmpty {
            try await sendToUpstream(leftover, upstream: upstream)
        }
        relayUpstreamToClient(upstream: upstream)
        relayClientToUpstream(upstream: upstream)
    }

    private func markTunnel() {
        lock.withLock {
            isTunnel = true
        }
    }

    private func registerUpstream(_ connection: NWConnection) throws {
        let alreadyClosed: Bool = lock.withLock {
            if closed {
                return true
            }
            upstream = connection
            return false
        }
        if alreadyClosed {
            connection.cancel()
            throw Aria2SafeProxyError.connectFailed(L10n.t("connection closed"))
        }
    }

    private func handleCleanEOF(fromClient: Bool) {
        let shouldClose: Bool = lock.withLock {
            if !isTunnel {
                return true
            }
            if fromClient {
                clientReadClosed = true
            } else {
                upstreamReadClosed = true
            }
            return clientReadClosed && upstreamReadClosed
        }
        if shouldClose {
            close()
        }
    }

    private func openUpstream(ip: String, port: UInt16) async throws -> NWConnection {
        let upstream = NWConnection(
            host: NWEndpoint.Host(ip),
            port: NWEndpoint.Port(rawValue: port) ?? 443,
            using: .tcp
        )
        try registerUpstream(upstream)
        let ready: Bool = try await withCheckedThrowingContinuation { continuation in
            let box = BoolContinuationBox(continuation: continuation)
            upstream.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    box.resume(returning: true)
                case .failed(let error):
                    box.resume(throwing: Aria2SafeProxyError.connectFailed(error.localizedDescription))
                case .cancelled:
                    box.resume(throwing: Aria2SafeProxyError.connectFailed(L10n.t("connection cancelled")))
                default:
                    break
                }
            }
            upstream.start(queue: self.queue)
        }
        guard ready else {
            throw Aria2SafeProxyError.connectFailed(L10n.t("connection not established"))
        }
        return upstream
    }

    private func sendToUpstream(_ data: Data, upstream: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            upstream.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: Aria2SafeProxyError.connectFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func relayUpstreamToClient(upstream: NWConnection) {
        upstream.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            let sendEOF: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                self.client.send(
                    content: nil,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] sendError in
                        guard let self else { return }
                        if sendError != nil {
                            self.close()
                        } else {
                            self.handleCleanEOF(fromClient: false)
                        }
                    }
                )
            }

            if let data, !data.isEmpty {
                self.client.send(content: data, completion: .contentProcessed { [weak self] sendError in
                    guard let self else { return }
                    if sendError != nil || error != nil {
                        self.close()
                        return
                    }
                    if isComplete {
                        sendEOF()
                    } else {
                        self.relayUpstreamToClient(upstream: upstream)
                    }
                })
            } else if error != nil {
                self.close()
            } else if isComplete {
                sendEOF()
            } else {
                self.relayUpstreamToClient(upstream: upstream)
            }
        }
    }

    private func relayClientToUpstream(upstream: NWConnection) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            let sendEOF: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                upstream.send(
                    content: nil,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { [weak self] sendError in
                        guard let self else { return }
                        if sendError != nil {
                            self.close()
                        } else {
                            self.handleCleanEOF(fromClient: true)
                        }
                    }
                )
            }

            if let data, !data.isEmpty {
                upstream.send(content: data, completion: .contentProcessed { [weak self] sendError in
                    guard let self else { return }
                    if sendError != nil || error != nil {
                        self.close()
                        return
                    }
                    if isComplete {
                        sendEOF()
                    } else {
                        self.relayClientToUpstream(upstream: upstream)
                    }
                })
            } else if error != nil {
                self.close()
            } else if isComplete {
                sendEOF()
            } else {
                self.relayClientToUpstream(upstream: upstream)
            }
        }
    }

    private func send(status: Int, reason: String, extraHeaders: [String: String] = [:]) {
        var response = "HTTP/1.1 \(status) \(reason)\r\n"
        for (key, value) in extraHeaders {
            response += "\(key): \(value)\r\n"
        }
        response += "Content-Length: 0\r\nConnection: close\r\n\r\n"
        let data = Data(response.utf8)
        client.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    private func sendRaw(_ data: Data) {
        client.send(content: data, completion: .contentProcessed { _ in })
    }
}

private struct ProxyRequest {
    let method: String
    let target: String
    let headers: [String: String]

    init?(header: Data) {
        let text = String(decoding: header, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3 else { return nil }
        method = String(parts[0]).uppercased()
        target = String(parts[1])
        var parsedHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            parsedHeaders[key] = value
        }
        headers = parsedHeaders
    }

    func isAuthorized(using credentials: Aria2SafeProxy.Credentials?) -> Bool {
        guard let credentials,
              let value = headers["proxy-authorization"] else {
            return false
        }
        return value == credentials.authorizationHeader
    }
}

private struct HostPort {
    let host: String
    let port: UInt16

    init?(_ raw: String) {
        if raw.hasPrefix("[") {
            guard let closing = raw.firstIndex(of: "]") else { return nil }
            let host = String(raw[raw.index(after: raw.startIndex)..<closing])
            let remainder = raw[raw.index(after: closing)...]
            guard remainder.isEmpty || remainder.hasPrefix(":"),
                  let port = remainder.isEmpty ? 443 : UInt16(remainder.dropFirst()) else { return nil }
            self.host = host
            self.port = port
        } else {
            let parts = raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let first = parts.first, !first.isEmpty,
                  let port = parts.count == 1 ? 443 : UInt16(parts[1]) else { return nil }
            self.host = String(first)
            self.port = port
        }
    }
}

private final class BoolContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Error>?

    init(continuation: CheckedContinuation<Bool, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: Bool) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}
