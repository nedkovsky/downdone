import Foundation

struct HTTPProbeResponse: Sendable {
    let url: URL
    let statusCode: Int
    let headers: [String: String]
    let redirectURL: URL?

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    var isRedirect: Bool {
        [301, 302, 303, 307, 308].contains(statusCode) && redirectURL != nil
    }
}

enum HTTPProbeError: LocalizedError, Equatable {
    case invalidResponse
    case tooManyRedirects
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            L10n.t("The server returned an unexpected response.")
        case .tooManyRedirects:
            L10n.t("Too many redirects.")
        case .network(let details):
            L10n.f("Failed to connect to the server. %@", details)
        }
    }
}

/// Один ограниченный запрос без тела ответа. Редиректы не выполняются
/// автоматически: HTTPResolver проверяет каждый адрес и идёт дальше сам.
final class HTTPProbeClient: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var contexts: [Int: ProbeContext] = [:]
    private var session: URLSession!

    override init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.connectionProxyDictionary = [:]
        super.init()
        session = URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: nil
        )
    }

    deinit {
        session.invalidateAndCancel()
    }

    func probe(_ request: URLRequest) async throws -> HTTPProbeResponse {
        try Task.checkCancellation()
        let taskBox = ProbeTaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                let context = ProbeContext(continuation: continuation, task: task)
                lock.lock()
                contexts[task.taskIdentifier] = context
                lock.unlock()
                taskBox.set(task)
                task.resume()
            }
        } onCancel: {
            taskBox.cancel()
        }
    }

    // MARK: - URLSession delegates

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let httpResponse = response as? HTTPURLResponse else {
            finish(task: dataTask, result: .failure(HTTPProbeError.invalidResponse))
            completionHandler(.cancel)
            return
        }
        finish(task: dataTask, result: .success(makeResponse(httpResponse, redirectURL: nil)))
        completionHandler(.cancel)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        finish(
            task: task,
            result: .success(makeResponse(response, redirectURL: request.url))
        )
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            finish(task: task, result: .failure(HTTPProbeError.network(error.localizedDescription)))
        } else {
            finish(task: task, result: .failure(HTTPProbeError.invalidResponse))
        }
    }

    // MARK: - Completion

    private func makeResponse(
        _ response: HTTPURLResponse,
        redirectURL: URL?
    ) -> HTTPProbeResponse {
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            headers[String(describing: key).lowercased()] = String(describing: value)
        }
        let url = response.url ?? URL(string: "https://invalid.invalid")!
        return HTTPProbeResponse(
            url: url,
            statusCode: response.statusCode,
            headers: headers,
            redirectURL: redirectURL
        )
    }

    private func finish(task: URLSessionTask, result: Result<HTTPProbeResponse, Error>) {
        lock.lock()
        guard let context = contexts.removeValue(forKey: task.taskIdentifier),
              !context.finished else {
            lock.unlock()
            return
        }
        context.finished = true
        lock.unlock()

        switch result {
        case .success(let response):
            context.task?.cancel()
            context.continuation.resume(returning: response)
        case .failure(let error):
            context.task?.cancel()
            context.continuation.resume(throwing: error)
        }
    }
}

private final class ProbeContext: @unchecked Sendable {
    let continuation: CheckedContinuation<HTTPProbeResponse, Error>
    weak var task: URLSessionDataTask?
    var finished = false

    init(continuation: CheckedContinuation<HTTPProbeResponse, Error>, task: URLSessionDataTask) {
        self.continuation = continuation
        self.task = task
    }
}

private final class ProbeTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?

    func set(_ task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}
