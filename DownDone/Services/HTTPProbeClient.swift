import Foundation

struct HTTPProbeResponse: Sendable {
    let url: URL
    let statusCode: Int
    let headers: [String: String]

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    var redirectURL: URL? {
        guard let location = header("Location"), !location.isEmpty else { return nil }
        return URL(string: location, relativeTo: url)?.absoluteURL
    }
}

enum HTTPProbeError: LocalizedError, Equatable {
    case invalidResponse
    case tooManyRedirects
    case bodyTooLarge
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            L10n.t("The server returned an unexpected response.")
        case .tooManyRedirects:
            L10n.t("Too many redirects.")
        case .bodyTooLarge:
            L10n.t("service page is too large")
        case .network(let details):
            L10n.f("Failed to connect to the server. %@", details)
        }
    }
}

/// A single HTTP(S) request with a pinned destination address. curl keeps the
/// original URL hostname for Host, TLS SNI and certificate verification.
struct HTTPProbeClient: Sendable {
    let allowLoopbackForTesting: Bool

    func probe(_ request: URLRequest) async throws -> HTTPProbeResponse {
        try await load(request, maxBodyBytes: 1, headerOnly: true).response
    }

    func fetch(_ url: URL, maxBodyBytes: Int) async throws -> (response: HTTPProbeResponse, body: Data) {
        try await load(URLRequest(url: url), maxBodyBytes: maxBodyBytes, headerOnly: false)
    }

    private func load(
        _ request: URLRequest,
        maxBodyBytes: Int,
        headerOnly: Bool
    ) async throws -> (response: HTTPProbeResponse, body: Data) {
        guard let url = request.url, let host = url.host else {
            throw HTTPProbeError.invalidResponse
        }
        try HTTPURLPolicy.validate(url, allowLoopbackForTesting: allowLoopbackForTesting)
        let port = url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
        guard (1...65_535).contains(port), maxBodyBytes >= 0 else {
            throw HTTPProbeError.invalidResponse
        }
        let address = try await HTTPURLPolicy.validatedAddress(for: host, allowLoopbackForTesting: allowLoopbackForTesting)
        let target = address.contains(":") && !address.hasPrefix("[") ? "[\(address)]" : address

        // Disable user curl configuration, environment proxies and URL globbing.
        // The empty match fields in --connect-to apply this pin to the single URL.
        var arguments = [
            "--disable", "--silent", "--globoff",
            "--noproxy", "*", "--proto", "=http,https",
            "--connect-to", "::\(target):\(port)",
            "--connect-timeout", "20", "--max-time", "30"
        ]
        let method = request.httpMethod ?? "GET"
        switch method {
        case "HEAD":
            arguments.append("--head")
        case "GET":
            arguments += ["--include", "--max-filesize", String(max(1, maxBodyBytes))]
        default:
            throw HTTPProbeError.invalidResponse
        }
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            arguments += ["--header", "\(key): \(value)"]
        }
        // URLs can contain signed access tokens. Supply them on stdin so they
        // cannot appear in process arguments.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("downdone-http-\(UUID().uuidString)", isDirectory: true)
        let config = directory.appendingPathComponent("request")
        let escapedURL = url.absoluteString
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        defer { try? FileManager.default.removeItem(at: directory) }
        try SecureFiles.createPrivateFile(at: config, contents: Data("url = \"\(escapedURL)\"\n".utf8))
        let input = try FileHandle(forReadingFrom: config)
        defer { try? input.close() }
        try FileManager.default.removeItem(at: config)
        arguments += ["--config", "-"]

        let result: ProcessResult
        do {
            result = try await ProcessRunner.shared.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/curl"),
                arguments: arguments,
                timeout: 31,
                standardInput: input,
                outputLimit: maxBodyBytes + 64 * 1024
            )
        } catch ProcessRunnerError.outputLimitExceeded {
            throw HTTPProbeError.bodyTooLarge
        }
        // Exit 63 means the body cap was reached. A metadata probe still
        // consumes the headers when a server ignored the Range request.
        guard !result.timedOut, result.exitCode == 0 || result.exitCode == 63 else {
            throw HTTPProbeError.network("curl (\(result.exitCode))")
        }
        let response = try Self.parseResponse(result.stdout, url: url)
        if !headerOnly, ![301, 302, 303, 307, 308].contains(response.response.statusCode),
           result.exitCode == 63 || response.body.count > maxBodyBytes {
            throw HTTPProbeError.bodyTooLarge
        }
        return response
    }

    private static func parseResponse(
        _ data: Data,
        url: URL
    ) throws -> (response: HTTPProbeResponse, body: Data) {
        let separator = Data("\r\n\r\n".utf8)
        var remaining = data
        while let end = remaining.range(of: separator) {
            let head = remaining[..<end.lowerBound]
            let text = String(data: head, encoding: .utf8)
                ?? String(data: head, encoding: .isoLatin1)
                ?? String(decoding: head, as: UTF8.self)
            let lines = text.components(separatedBy: "\r\n")
            let status = lines[0].split(separator: " ", maxSplits: 2)
            guard status.count >= 2, status[0].hasPrefix("HTTP/"), let code = Int(status[1]) else {
                break
            }
            remaining = remaining[end.upperBound...]
            if (100...199).contains(code), code != 101 {
                continue
            }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let separator = line.firstIndex(of: ":") else { continue }
                let name = line[..<separator].lowercased()
                headers[name] = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            }
            return (HTTPProbeResponse(url: url, statusCode: code, headers: headers), remaining)
        }
        throw HTTPProbeError.invalidResponse
    }
}
