import Darwin
import Foundation

struct Aria2RPCEndpoint: Sendable {
    let port: UInt16
    let secret: String

    var rpcURL: URL {
        URL(string: "http://127.0.0.1:\(port)/jsonrpc")!
    }

    static func make() -> Aria2RPCEndpoint? {
        guard let port = allocateLoopbackPort() else { return nil }
        let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        return Aria2RPCEndpoint(port: port, secret: secret)
    }

    private static func allocateLoopbackPort() -> UInt16? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0

        var loopback = in_addr()
        guard inet_pton(AF_INET, "127.0.0.1", &loopback) == 1 else { return nil }
        address.sin_addr = loopback

        var reuse: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return nil }

        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(descriptor, sockaddrPointer, &length)
            }
        }
        guard nameResult == 0 else { return nil }

        return UInt16(bigEndian: address.sin_port)
    }
}

struct Aria2DownloadStatus: Sendable, Equatable {
    let gid: String
    let status: String
    let totalLength: Int64?
    let completedLength: Int64
    let downloadSpeed: Double?
    let errorCode: Int?
    let errorMessage: String?
    let connections: Int?

    var isComplete: Bool { status == "complete" }
    var isError: Bool { status == "error" || (errorCode ?? 0) != 0 }
}

/// Структурированный статус BitTorrent-загрузки aria2. Все поля приходят
/// из RPC; человекочитаемый вывод процесса не парсится.
struct Aria2TorrentStatus: Sendable, Equatable {
    let gid: String
    let status: String
    let totalLength: Int64?
    let completedLength: Int64
    let uploadLength: Int64
    let downloadSpeed: Double?
    let uploadSpeed: Double?
    let connections: Int
    let seeders: Int
    let isSeeder: Bool
    let errorCode: Int?
    let errorMessage: String?
    let verifiedLength: Int64?
    let verifyIntegrityPending: Bool
    let infoHash: String?
    let files: [Aria2TorrentFileStatus]

    var isComplete: Bool { status == "complete" }
    var isPaused: Bool { status == "paused" }
    var isWaiting: Bool { status == "waiting" }
    var isError: Bool { status == "error" || (errorCode ?? 0) != 0 }
    var hasPeers: Bool { connections > 0 }

    func completedLength(forSelected indices: Set<Int>) -> Int64 {
        guard !files.isEmpty else { return completedLength }
        return files.reduce(into: Int64(0)) { sum, file in
            guard indices.contains(file.index) else { return }
            let (result, overflow) = sum.addingReportingOverflow(file.completedLength)
            sum = overflow ? Int64.max : result
        }
    }

    init?(dictionary: [String: Any]) {
        guard let gid = Aria2ValueParser.string(dictionary["gid"]) else { return nil }
        self.gid = gid
        self.status = Aria2ValueParser.string(dictionary["status"]) ?? "unknown"
        self.totalLength = Aria2ValueParser.int64(dictionary["totalLength"]).flatMap { $0 > 0 ? $0 : nil }
        self.completedLength = max(0, Aria2ValueParser.int64(dictionary["completedLength"]) ?? 0)
        self.uploadLength = max(0, Aria2ValueParser.int64(dictionary["uploadLength"]) ?? 0)
        self.downloadSpeed = Aria2ValueParser.double(dictionary["downloadSpeed"]).flatMap { $0 > 0 ? $0 : nil }
        self.uploadSpeed = Aria2ValueParser.double(dictionary["uploadSpeed"]).flatMap { $0 > 0 ? $0 : nil }
        self.connections = max(0, Aria2ValueParser.int(dictionary["connections"]) ?? 0)
        self.seeders = max(0, Aria2ValueParser.int(dictionary["numSeeders"]) ?? 0)
        self.isSeeder = Aria2ValueParser.bool(dictionary["seeder"]) ?? false
        self.errorCode = Aria2ValueParser.int(dictionary["errorCode"])
        self.errorMessage = Aria2ValueParser.string(dictionary["errorMessage"])
        self.verifiedLength = Aria2ValueParser.int64(dictionary["verifiedLength"])
        self.verifyIntegrityPending = Aria2ValueParser.bool(dictionary["verifyIntegrityPending"]) ?? false
        self.infoHash = Aria2ValueParser.string(dictionary["infoHash"])
        self.files = (dictionary["files"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let index = Aria2ValueParser.int(entry["index"]) else { return nil }
            return Aria2TorrentFileStatus(
                index: index,
                length: max(0, Aria2ValueParser.int64(entry["length"]) ?? 0),
                completedLength: max(0, Aria2ValueParser.int64(entry["completedLength"]) ?? 0),
                selected: Aria2ValueParser.bool(entry["selected"]) ?? false
            )
        }
    }
}

struct Aria2TorrentFileStatus: Sendable, Equatable {
    let index: Int
    let length: Int64
    let completedLength: Int64
    let selected: Bool
}

struct Aria2PeerInfo: Sendable, Equatable {
    let peerId: String
    let ip: String
    let port: Int
    let amChoking: Bool
    let peerChoking: Bool
    let downloadSpeed: Double
    let uploadSpeed: Double
    let isSeeder: Bool

    var isUploading: Bool { uploadSpeed > 0 }

    init?(dictionary: [String: Any]) {
        guard let ip = Aria2ValueParser.string(dictionary["ip"]), !ip.isEmpty else { return nil }
        self.peerId = Aria2ValueParser.string(dictionary["peerId"]) ?? ""
        self.ip = ip
        self.port = max(0, Aria2ValueParser.int(dictionary["port"]) ?? 0)
        self.amChoking = Aria2ValueParser.bool(dictionary["amChoking"]) ?? false
        self.peerChoking = Aria2ValueParser.bool(dictionary["peerChoking"]) ?? false
        self.downloadSpeed = max(0, Aria2ValueParser.double(dictionary["downloadSpeed"]) ?? 0)
        self.uploadSpeed = max(0, Aria2ValueParser.double(dictionary["uploadSpeed"]) ?? 0)
        self.isSeeder = Aria2ValueParser.bool(dictionary["seeder"]) ?? false
    }
}

private enum Aria2ValueParser {
    static func string(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    static func int(_ value: Any?) -> Int? {
        if let string = value as? String { return Int(string) }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }

    static func int64(_ value: Any?) -> Int64? {
        if let string = value as? String { return Int64(string) }
        if let number = value as? NSNumber { return number.int64Value }
        return nil
    }

    static func double(_ value: Any?) -> Double? {
        if let string = value as? String { return Double(string) }
        if let number = value as? NSNumber { return number.doubleValue }
        return nil
    }

    static func bool(_ value: Any?) -> Bool? {
        if let bool = value as? Bool { return bool }
        if let string = value as? String { return string == "true" }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }
}

enum Aria2RPCError: LocalizedError, Equatable {
    case invalidResponse
    case rpc(String)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            L10n.t("Local aria2 RPC returned an unexpected response.")
        case .rpc(let message):
            L10n.f("aria2 reported an error: %@", message)
        case .unavailable(let details):
            L10n.f("Failed to connect to local aria2 RPC. %@", details)
        }
    }
}

/// JSON-RPC клиент aria2. Слушает только 127.0.0.1, не использует cookies,
/// кэш и прокси. Секрет передаётся только в теле запроса.
final class Aria2RPCClient: @unchecked Sendable {
    private let endpoint: Aria2RPCEndpoint
    private let session: URLSession

    init(endpoint: Aria2RPCEndpoint) {
        self.endpoint = endpoint

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]

        self.session = URLSession(
            configuration: configuration,
            delegate: Aria2NoRedirectDelegate(),
            delegateQueue: nil
        )
    }

    func waitUntilReady(timeout: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        var lastError: Error?

        while Date() < deadline {
            if Task.isCancelled { throw CancellationError() }
            do {
                _ = try await version()
                return
            } catch {
                lastError = error
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }

        throw Aria2RPCError.unavailable(lastError?.localizedDescription ?? L10n.t("timed out"))
    }

    func version() async throws -> String {
        let result = try await call(method: "aria2.getVersion", params: [token])
        guard let version = result["version"] as? String else {
            throw Aria2RPCError.invalidResponse
        }
        return version
    }

    func tellStatus(gid: String) async throws -> Aria2DownloadStatus? {
        let keys = [
            "gid", "status", "totalLength", "completedLength",
            "downloadSpeed", "errorCode", "errorMessage", "connections"
        ]
        let result = try await call(method: "aria2.tellStatus", params: [token, gid, keys])
        return Aria2DownloadStatus(
            gid: string(result["gid"]) ?? gid,
            status: string(result["status"]) ?? "unknown",
            totalLength: int64(result["totalLength"]).flatMap { $0 > 0 ? $0 : nil },
            completedLength: max(0, int64(result["completedLength"]) ?? 0),
            downloadSpeed: double(result["downloadSpeed"]).flatMap { $0 > 0 ? $0 : nil },
            errorCode: int(result["errorCode"]),
            errorMessage: string(result["errorMessage"]),
            connections: int(result["connections"])
        )
    }

    func shutdown(force: Bool) async {
        let method = force ? "aria2.forceShutdown" : "aria2.shutdown"
        _ = try? await call(method: method, params: [token])
    }

    // MARK: - BitTorrent (этап 10)

    func pause(gid: String) async throws {
        _ = try await callRaw(method: "aria2.pause", params: [token, gid])
    }

    func unpause(gid: String) async throws {
        _ = try await callRaw(method: "aria2.unpause", params: [token, gid])
    }

    func remove(gid: String, force: Bool = false) async throws {
        _ = try await callRaw(
            method: force ? "aria2.forceRemove" : "aria2.remove",
            params: [token, gid]
        )
    }

    func saveSession() async throws {
        _ = try await callRaw(method: "aria2.saveSession", params: [token])
    }

    func tellStatus(gid: String, keys: [String]) async throws -> [String: Any]? {
        let result = try await callRaw(method: "aria2.tellStatus", params: [token, gid, keys])
        return result as? [String: Any]
    }

    func torrentStatus(gid: String) async throws -> Aria2TorrentStatus? {
        let keys = [
            "gid", "status", "totalLength", "completedLength", "uploadLength",
            "downloadSpeed", "uploadSpeed", "connections", "numSeeders",
            "seeder", "errorCode", "errorMessage", "verifiedLength",
            "verifyIntegrityPending", "infoHash", "files"
        ]
        guard let result = try await tellStatus(gid: gid, keys: keys) else {
            return nil
        }
        return Aria2TorrentStatus(dictionary: result)
    }

    func getPeers(gid: String) async throws -> [Aria2PeerInfo] {
        let result = try await callRaw(method: "aria2.getPeers", params: [token, gid])
        guard let entries = result as? [[String: Any]] else {
            return []
        }
        return entries.compactMap(Aria2PeerInfo.init(dictionary:))
    }

    private var token: String { "token:\(endpoint.secret)" }

    private func call(method: String, params: [Any]) async throws -> [String: Any] {
        let result = try await callRaw(method: method, params: params)
        guard let dictionary = result as? [String: Any] else {
            throw Aria2RPCError.invalidResponse
        }
        return dictionary
    }

    private func callRaw(method: String, params: [Any]) async throws -> Any {
        guard endpoint.rpcURL.host == "127.0.0.1" else {
            throw Aria2RPCError.invalidResponse
        }

        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": UUID().uuidString,
            "method": method,
            "params": params
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let body = try? JSONSerialization.data(withJSONObject: payload) else {
            throw Aria2RPCError.invalidResponse
        }

        var request = URLRequest(url: endpoint.rpcURL)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            if let urlError = error as? URLError, urlError.code == .cancelled {
                throw CancellationError()
            }
            throw Aria2RPCError.unavailable(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw Aria2RPCError.invalidResponse
        }
        guard let rawObject = try? JSONSerialization.jsonObject(with: data),
              let object = rawObject as? [String: Any] else {
            throw Aria2RPCError.invalidResponse
        }
        if let error = object["error"] as? [String: Any] {
            let message = error["message"] as? String ?? L10n.t("unknown error")
            throw Aria2RPCError.rpc(message)
        }
        guard let result = object["result"] else {
            throw Aria2RPCError.invalidResponse
        }
        return result
    }

    private func string(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private func int(_ value: Any?) -> Int? {
        if let string = value as? String { return Int(string) }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }

    private func int64(_ value: Any?) -> Int64? {
        if let string = value as? String { return Int64(string) }
        if let number = value as? NSNumber { return number.int64Value }
        return nil
    }

    private func double(_ value: Any?) -> Double? {
        if let string = value as? String { return Double(string) }
        if let number = value as? NSNumber { return number.doubleValue }
        return nil
    }
}

private final class Aria2NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
