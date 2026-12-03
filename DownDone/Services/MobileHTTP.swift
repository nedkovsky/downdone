import CryptoKit
import Foundation
import Network

struct MobileHTTPError: Error {
    let status: Int
    init(_ status: Int) { self.status = status }
}

struct MobileHTTPRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let length: UInt64?

    init(_ data: Data) throws {
        guard let head = String(data: data, encoding: .ascii) else { throw MobileHTTPError(400) }
        var lines = head.components(separatedBy: "\r\n")
        let request = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[2] == "HTTP/1.1",
              request[1].hasPrefix("/"), request[1].utf8.count <= 512,
              request[1].utf8.allSatisfy({ (33...126).contains($0) }),
              !request[1].contains("?"), !request[1].contains("#") else { throw MobileHTTPError(400) }
        method = String(request[0])
        path = String(request[1])
        var fields: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { throw MobileHTTPError(400) }
            let key = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  value.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }),
                  fields.updateValue(value, forKey: key) == nil else { throw MobileHTTPError(400) }
        }
        guard fields["transfer-encoding"] == nil else { throw MobileHTTPError(400) }
        if let value = fields["content-length"] {
            guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let parsed = UInt64(value) else { throw MobileHTTPError(400) }
            length = parsed
        } else {
            length = nil
        }
        headers = fields
    }

    var webSocketKey: String? {
        guard method == "GET", (length ?? 0) == 0,
              headers["upgrade"]?.lowercased() == "websocket",
              headers["connection"]?.lowercased().split(separator: ",")
                .contains(where: { $0.trimmingCharacters(in: .whitespaces) == "upgrade" }) == true,
              headers["sec-websocket-version"] == "13",
              let key = headers["sec-websocket-key"], Data(base64Encoded: key)?.count == 16 else { return nil }
        return key
    }
}

// One reader owns the buffered bytes. The WebSocket's reader and writer share
// the NWConnection, while each outbound frame is sent as one complete buffer.
actor MobileHTTPSocket {
    private nonisolated let connection: NWConnection
    private var buffered = Data()
    private var eof = false

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    nonisolated func close() { connection.forceCancel() }

    func request() async throws -> MobileHTTPRequest {
        let delimiter = Data([13, 10, 13, 10])
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(6))
        while buffered.count <= 16_384 {
            if let found = buffered.range(of: delimiter), found.lowerBound <= 16_384 {
                let header = buffered.prefix(upTo: found.lowerBound)
                buffered.removeFirst(found.upperBound)
                return try MobileHTTPRequest(Data(header))
            }
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { throw LANError.timedOut }
            buffered.append(try await receive(maximum: 4096, timeout: remaining))
        }
        throw MobileHTTPError(431)
    }

    func read(maximum: Int) async throws -> Data {
        if !buffered.isEmpty {
            let count = min(maximum, buffered.count)
            let bytes = Data(buffered.prefix(count))
            buffered.removeFirst(count)
            return bytes
        }
        return try await receive(maximum: maximum)
    }

    func readExactly(_ count: Int) async throws -> Data {
        var bytes = Data()
        while bytes.count < count {
            bytes.append(try await read(maximum: count - bytes.count))
        }
        return bytes
    }

    private func receive(maximum: Int, timeout: Duration = .seconds(45)) async throws -> Data {
        guard !eof else { throw LANError.disconnected }
        let (data, done): (Data, Bool) = try await io(timeout: timeout) { [connection] completion in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, done, error in
                if let error { completion(.failure(error)) }
                else { completion(.success((data ?? Data(), done))) }
            }
        }
        eof = done
        guard !data.isEmpty else { throw LANError.disconnected }
        return data
    }

    nonisolated func send(_ data: Data, final: Bool = false) async throws {
        let _: Void = try await io { [connection] completion in
            connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { error in
                if let error { completion(.failure(error)) }
                else { completion(.success(())) }
            })
        }
    }

    nonisolated private func io<T: Sendable>(
        timeout: Duration = .seconds(45),
        _ begin: @escaping @Sendable (@escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { [self] in
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await withCheckedThrowingContinuation { continuation in
                        begin { continuation.resume(with: $0) }
                    }
                } onCancel: {
                    close()
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw LANError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    nonisolated func response(_ status: Int, headers: [String: String] = [:], body: Data = Data(),
                              length: UInt64? = nil, final: Bool = true) async throws {
        let reason = switch status {
        case 200: "OK"
        case 201: "Created"
        case 204: "No Content"
        case 206: "Partial Content"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 409: "Conflict"
        case 413: "Payload Too Large"
        case 415: "Unsupported Media Type"
        case 416: "Range Not Satisfiable"
        case 417: "Expectation Failed"
        case 431: "Request Header Fields Too Large"
        case 503: "Service Unavailable"
        default: "Internal Server Error"
        }
        var fields = [
            "Connection": "close", "Cache-Control": "no-store", "Referrer-Policy": "strict-origin",
            "X-Content-Type-Options": "nosniff", "X-Frame-Options": "DENY"
        ]
        if status != 204 { fields["Content-Length"] = String(length ?? UInt64(body.count)) }
        for (key, value) in headers { fields[key] = value }
        var payload = Data(("HTTP/1.1 \(status) \(reason)\r\n" +
                            fields.map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n").utf8)
        payload.append(body)
        try await send(payload, final: final)
    }

    nonisolated func upgrade(key: String) async throws {
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        let accept = Data(digest).base64EncodedString()
        try await send(Data("""
        HTTP/1.1 101 Switching Protocols\r
        Upgrade: websocket\r
        Connection: Upgrade\r
        Sec-WebSocket-Accept: \(accept)\r
        \r

        """.utf8))
    }

    nonisolated func acceptBody(for request: MobileHTTPRequest) async throws {
        guard let expectation = request.headers["expect"] else { return }
        guard expectation.lowercased() == "100-continue" else { throw MobileHTTPError(417) }
        try await send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
    }

    nonisolated func webSocketFrame(_ opcode: UInt8, _ data: Data = Data()) async throws {
        var header = Data([0x80 | opcode])
        if data.count < 126 {
            header.append(UInt8(data.count))
        } else if data.count <= 65_535 {
            header.append(contentsOf: [126, UInt8(data.count >> 8), UInt8(truncatingIfNeeded: data.count)])
        } else {
            throw MobileHTTPError(500)
        }
        header.append(data)
        try await send(header)
    }

    func readWebSocketControl() async throws -> (opcode: UInt8, data: Data) {
        let head = Array(try await readExactly(2))
        let opcode = head[0] & 0x0f
        let length = Int(head[1] & 0x7f)
        guard head[0] & 0xf0 == 0x80, (8...10).contains(opcode), head[1] & 0x80 != 0,
              length <= 125, opcode != 8 || length != 1 else { throw MobileHTTPError(400) }
        let mask = Array(try await readExactly(4))
        let payload = try await readExactly(length)
        return (opcode, Data(payload.enumerated().map { $0.element ^ mask[$0.offset % 4] }))
    }
}

struct MobileHTTPRange {
    let start: UInt64
    let length: UInt64

    init?(_ field: String, size: UInt64) {
        guard size > 0, field.hasPrefix("bytes=") else { return nil }
        let parts = field.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = UInt64(parts[1]), suffix > 0 else { return nil }
            length = min(suffix, size)
            start = size - length
        } else {
            guard let first = UInt64(parts[0]), first < size else { return nil }
            let last = parts[1].isEmpty ? size - 1 : UInt64(parts[1])
            guard let last, last >= first else { return nil }
            start = first
            length = min(last, size - 1) - first + 1
        }
    }
}
