import Darwin
import Foundation

/// Локальная точка RC API для одного процесса rclone.
/// Сервер слушает только 127.0.0.1 и требует случайные логин/пароль.
struct RcloneRCEndpoint: Sendable {
    let port: UInt16
    let username: String
    let password: String

    var statsURL: URL {
        URL(string: "http://127.0.0.1:\(port)/core/stats")!
    }

    static func make() -> RcloneRCEndpoint? {
        guard let port = allocateLoopbackPort() else { return nil }
        return RcloneRCEndpoint(
            port: port,
            username: "yd-\(UUID().uuidString.lowercased())",
            password: UUID().uuidString.lowercased() + UUID().uuidString.lowercased()
        )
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

private struct RcloneRCStatsResponse: Decodable {
    let bytes: Int64?
    let totalBytes: Int64?
    let speed: Double?
    let eta: Double?

    var snapshot: RcloneProgressSnapshot {
        RcloneProgressSnapshot(
            bytes: max(0, bytes ?? 0),
            totalBytes: totalBytes.flatMap { $0 > 0 ? $0 : nil },
            speed: speed.flatMap { $0 > 0 ? $0 : nil },
            eta: eta.flatMap { $0 >= 0 ? $0 : nil }
        )
    }
}

/// HTTP-клиент для локального RC API rclone. Редиректы запрещены,
/// прокси отключены, запросы идут только на 127.0.0.1.
final class RcloneRCClient: @unchecked Sendable {
    private let endpoint: RcloneRCEndpoint
    private let authorization: String
    private let session: URLSession

    init?(endpoint: RcloneRCEndpoint) {
        let credentials = "\(endpoint.username):\(endpoint.password)"
        guard let data = credentials.data(using: .utf8) else { return nil }

        self.endpoint = endpoint
        self.authorization = "Basic \(data.base64EncodedString())"

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 5
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]

        self.session = URLSession(
            configuration: configuration,
            delegate: NoRedirectDelegate(),
            delegateQueue: nil
        )
    }

    func fetchStats() async -> RcloneProgressSnapshot? {
        var request = URLRequest(url: endpoint.statsURL)
        guard request.url?.host == "127.0.0.1" else { return nil }

        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.timeoutInterval = 2
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                return nil
            }
            return try JSONDecoder().decode(RcloneRCStatsResponse.self, from: data).snapshot
        } catch {
            return nil
        }
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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
