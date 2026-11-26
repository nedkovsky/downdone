import Foundation

protocol YandexPublicAPIProtocol: Sendable {
    func resource(
        publicKey: String,
        path: String,
        limit: Int?,
        offset: Int?
    ) async throws -> PublicResource

    func listAll(publicKey: String, path: String) async throws -> [PublicResource]

    func downloadLink(publicKey: String, path: String) async throws -> URL
}

extension YandexPublicAPIProtocol {
    func resource(publicKey: String, path: String) async throws -> PublicResource {
        try await resource(publicKey: publicKey, path: path, limit: nil, offset: nil)
    }
}

/// Клиент официального публичного API Яндекс Диска.
/// OAuth-заголовки не отправляются: публичные ресурсы доступны по public_key.
final class YandexPublicAPI: @unchecked Sendable, YandexPublicAPIProtocol {
    static let shared = YandexPublicAPI()

    private let session: URLSession
    private let baseURL = "https://cloud-api.yandex.net/v1/disk/public/resources"
    private let pageSize = 200
    private let maxPages = 10_000

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false

        self.session = URLSession(
            configuration: configuration,
            delegate: PublicAPIRedirectGuard(),
            delegateQueue: nil
        )
    }

    func resource(
        publicKey: String,
        path: String,
        limit: Int? = nil,
        offset: Int? = nil
    ) async throws -> PublicResource {
        var components = try resourceComponents(publicKey: publicKey, path: path)
        if let limit { components.queryItems?.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let offset { components.queryItems?.append(URLQueryItem(name: "offset", value: String(offset))) }

        guard let url = components.url, PublicURLPolicy.isAllowedAPIURL(url) else {
            throw PublicAPIError.invalidLink
        }

        let data = try await perform(url: url)
        do {
            return try JSONDecoder().decode(PublicResource.self, from: data)
        } catch {
            throw PublicAPIError.invalidResponse
        }
    }

    /// Загружает все страницы содержимого публичной папки.
    func listAll(publicKey: String, path: String) async throws -> [PublicResource] {
        var all: [PublicResource] = []
        var offset = 0

        for _ in 0..<maxPages {
            let page = try await resource(
                publicKey: publicKey,
                path: path,
                limit: pageSize,
                offset: offset
            )
            guard page.isDirectory else { return [] }

            let items = page.embedded?.items ?? []
            all.append(contentsOf: items)

            let total = page.embedded?.total ?? all.count
            offset += items.count

            if items.isEmpty || offset >= total {
                break
            }
            if items.count < pageSize {
                break
            }
        }

        return all
    }

    /// Возвращает временную прямую ссылку на файл.
    /// Ссылка не должна кэшироваться или использоваться как постоянный идентификатор.
    func downloadLink(publicKey: String, path: String) async throws -> URL {
        let components = try downloadComponents(publicKey: publicKey, path: path)
        guard let url = components.url, PublicURLPolicy.isAllowedAPIURL(url) else {
            throw PublicAPIError.invalidLink
        }

        let data = try await perform(url: url)
        let link: PublicDownloadLink
        do {
            link = try JSONDecoder().decode(PublicDownloadLink.self, from: data)
        } catch {
            throw PublicAPIError.invalidResponse
        }

        guard link.templated != true,
              link.method?.uppercased() != "POST",
              let href = link.href,
              let downloadURL = URL(string: href),
              PublicURLPolicy.isAllowedDownloadURL(downloadURL) else {
            throw PublicAPIError.redirectBlocked
        }
        return downloadURL
    }

    // MARK: - URLs

    private func resourceComponents(publicKey: String, path: String) throws -> URLComponents {
        try buildComponents(publicKey: publicKey, path: path, endpoint: baseURL)
    }

    private func downloadComponents(publicKey: String, path: String) throws -> URLComponents {
        try buildComponents(publicKey: publicKey, path: path, endpoint: baseURL + "/download")
    }

    private func buildComponents(publicKey: String, path: String, endpoint: String) throws -> URLComponents {
        guard let url = URL(string: endpoint) else {
            throw PublicAPIError.invalidLink
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var query = [URLQueryItem]()
        query.append(URLQueryItem(name: "public_key", value: publicKey))
        if !path.isEmpty && path != "/" {
            query.append(URLQueryItem(name: "path", value: path))
        }
        components?.queryItems = query
        return components ?? URLComponents()
    }

    // MARK: - HTTP

    private func perform(url: URL) async throws -> Data {
        var lastError: PublicAPIError?
        for attempt in 1...2 {
            do {
                return try await performOnce(url: url)
            } catch let error as PublicAPIError {
                switch error {
                case .rateLimited, .server:
                    lastError = error
                    if attempt == 1 {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        continue
                    }
                    throw error
                default:
                    throw error
                }
            }
        }
        throw lastError ?? PublicAPIError.network(L10n.t("Please try again."))
    }

    private func performOnce(url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("DownDone/1.0", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled {
                throw CancellationError()
            }
            throw PublicAPIError.network(error.localizedDescription)
        } catch {
            if error is CancellationError { throw error }
            throw PublicAPIError.network(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw PublicAPIError.invalidResponse
        }
        if let finalURL = http.url, !PublicURLPolicy.isAllowedAPIURL(finalURL) {
            throw PublicAPIError.redirectBlocked
        }

        if (200...299).contains(http.statusCode) {
            return data
        }

        let description = Self.serverDescription(from: data)
        switch http.statusCode {
        case 401:
            throw PublicAPIError.authRequired
        case 403:
            throw PublicAPIError.accessDenied(description)
        case 404, 410:
            throw PublicAPIError.notFound
        case 429:
            throw PublicAPIError.rateLimited
        case 500...599:
            throw PublicAPIError.server(description ?? L10n.t("Please try again later."))
        case 300...399:
            throw PublicAPIError.redirectBlocked
        default:
            throw PublicAPIError.server(description ?? L10n.f("Response code %lld.", http.statusCode))
        }
    }

    private static func serverDescription(from data: Data) -> String? {
        guard !data.isEmpty,
              let payload = try? JSONDecoder().decode(PublicAPIErrorPayload.self, from: data) else {
            return nil
        }
        let raw = payload.description ?? payload.message ?? payload.error
        guard let raw else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(400))
    }
}

// MARK: - Internal DTOs

private struct PublicDownloadLink: Decodable {
    let href: String?
    let method: String?
    let templated: Bool?
}

private struct PublicAPIErrorPayload: Decodable {
    let error: String?
    let description: String?
    let message: String?
}

private final class PublicAPIRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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
