import Foundation

struct PublicProgressSnapshot: Sendable {
    let bytes: Int64
    let totalBytes: Int64?
}

/// Загружает публичные файлы и папки через официальный API и HTTP.
/// Файлы пишутся потоково в скрытый partial-файл; при повторе используется Range.
struct PublicDownloadEngine: Sendable {
    let api: any YandexPublicAPIProtocol

    init(api: any YandexPublicAPIProtocol = YandexPublicAPI.shared) {
        self.api = api
    }

    func download(
        publicKey: String,
        sourcePath: String,
        isDirectory: Bool,
        destinationURL: URL,
        expectedSize: Int64?,
        allowOverwrite: Bool,
        progress: @escaping @Sendable (PublicProgressSnapshot) -> Void
    ) async throws {
        if isDirectory {
            try await downloadFolder(
                publicKey: publicKey,
                rootPath: sourcePath,
                destination: destinationURL,
                allowOverwrite: allowOverwrite,
                progress: progress
            )
        } else {
            try await downloadFile(
                publicKey: publicKey,
                apiPath: sourcePath,
                destination: destinationURL,
                expectedSize: expectedSize,
                allowOverwrite: allowOverwrite,
                baseCompletedBytes: 0,
                aggregateTotal: expectedSize,
                progress: progress
            )
        }
    }

    // MARK: - Folder

    private func downloadFolder(
        publicKey: String,
        rootPath: String,
        destination: URL,
        allowOverwrite: Bool,
        progress: @escaping @Sendable (PublicProgressSnapshot) -> Void
    ) async throws {
        var allocator = LocalPathAllocator()
        var directories: [String] = []
        var files: [PlannedPublicFile] = []
        var visited: Set<String> = []
        var total: Int64 = 0

        func collect(apiPath: String, relativePath: String) async throws {
            guard !visited.contains(apiPath) else { return }
            visited.insert(apiPath)

            let items = try await api.listAll(publicKey: publicKey, path: apiPath)
            for item in items {
                try Task.checkCancellation()
                let localName = allocator.allocate(parent: relativePath, name: item.name)
                if item.isDirectory {
                    directories.append(localName)
                    let childAPIPath = item.path.isEmpty
                        ? joinedAPIPath(apiPath, item.name)
                        : item.path
                    try await collect(apiPath: childAPIPath, relativePath: localName)
                } else {
                    let file = PlannedPublicFile(
                        apiPath: item.path.isEmpty ? joinedAPIPath(apiPath, item.name) : item.path,
                        relativePath: localName,
                        size: item.size
                    )
                    files.append(file)
                    total += max(0, item.size ?? 0)
                }
            }
        }

        try await collect(apiPath: normalizedAPIPath(rootPath), relativePath: "")
        try Task.checkCancellation()

        try FileManager.default.createDirectory(
            at: destination,
            withIntermediateDirectories: true
        )
        for directory in directories {
            let url = destination.appendingPathComponent(directory, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        progress(PublicProgressSnapshot(bytes: 0, totalBytes: total > 0 ? total : nil))

        var completedBytes: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let fileDestination = destination.appendingPathComponent(file.relativePath)
            try FileManager.default.createDirectory(
                at: fileDestination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            if let size = file.size,
               let existingSize = Self.fileSize(at: fileDestination),
               existingSize == size {
                completedBytes += size
                progress(PublicProgressSnapshot(
                    bytes: completedBytes,
                    totalBytes: total > 0 ? total : nil
                ))
                continue
            }

            try await downloadFile(
                publicKey: publicKey,
                apiPath: file.apiPath,
                destination: fileDestination,
                expectedSize: file.size,
                allowOverwrite: allowOverwrite,
                baseCompletedBytes: completedBytes,
                aggregateTotal: total > 0 ? total : nil,
                progress: progress
            )

            if let size = Self.fileSize(at: fileDestination) {
                completedBytes += size
            } else if let size = file.size {
                completedBytes += size
            }
            progress(PublicProgressSnapshot(
                bytes: completedBytes,
                totalBytes: total > 0 ? total : nil
            ))
        }
    }

    // MARK: - File

    private func downloadFile(
        publicKey: String,
        apiPath: String,
        destination: URL,
        expectedSize: Int64?,
        allowOverwrite: Bool,
        baseCompletedBytes: Int64,
        aggregateTotal: Int64?,
        progress: @escaping @Sendable (PublicProgressSnapshot) -> Void
    ) async throws {
        if let expectedSize,
           let existing = Self.fileSize(at: destination),
           existing == expectedSize {
            progress(PublicProgressSnapshot(
                bytes: baseCompletedBytes + existing,
                totalBytes: aggregateTotal ?? expectedSize
            ))
            return
        }

        if FileManager.default.fileExists(atPath: destination.path) && !allowOverwrite {
            throw PublicDownloadConflict.destinationExists
        }

        let partialURL = Self.partialURL(for: destination)
        if let expectedSize,
           let partialSize = Self.fileSize(at: partialURL),
           partialSize == expectedSize {
            try Self.finalize(partialURL: partialURL, destination: destination, allowOverwrite: allowOverwrite)
            progress(PublicProgressSnapshot(
                bytes: baseCompletedBytes + expectedSize,
                totalBytes: aggregateTotal ?? expectedSize
            ))
            return
        }

        let maxAttempts = 5
        var lastError: Error?

        for attempt in 1...maxAttempts {
            try Task.checkCancellation()

            let downloadURL: URL
            do {
                downloadURL = try await api.downloadLink(publicKey: publicKey, path: apiPath)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < maxAttempts, Self.isRetryable(error) {
                    try await Self.backoff(attempt: attempt)
                    continue
                }
                throw error
            }

            do {
                let downloader = try HTTPRangeDownloader(
                    url: downloadURL,
                    partialURL: partialURL,
                    expectedTotal: expectedSize
                ) { fileBytes in
                    progress(PublicProgressSnapshot(
                        bytes: baseCompletedBytes + fileBytes,
                        totalBytes: aggregateTotal
                    ))
                }
                _ = try await downloader.start()

                if let expectedSize,
                   let actualSize = Self.fileSize(at: partialURL),
                   actualSize != expectedSize {
                    throw PublicDownloadError.sizeMismatch(expected: expectedSize, actual: actualSize)
                }

                try Self.finalize(partialURL: partialURL, destination: destination, allowOverwrite: allowOverwrite)

                if let finalSize = Self.fileSize(at: destination) {
                    progress(PublicProgressSnapshot(
                        bytes: baseCompletedBytes + finalSize,
                        totalBytes: aggregateTotal ?? expectedSize
                    ))
                }
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as HTTPRangeDownloadError {
                lastError = error
                if case .rangeNotSatisfiable = error {
                    try? FileManager.default.removeItem(at: partialURL)
                }
                if case .httpStatus(let status) = error,
                   [401, 403, 410].contains(status) {
                    if attempt < maxAttempts {
                        // Временная ссылка CDN могла истечь: получаем новую и
                        // продолжаем с уже скачанного partial-файла.
                        continue
                    }
                    throw PublicAPIError.accessDenied(
                        L10n.t("Downloading this file is forbidden or the temporary link is unavailable.")
                    )
                }
                if attempt < maxAttempts, Self.isRetryable(error) {
                    try await Self.backoff(attempt: attempt)
                    continue
                }
                throw Self.mapHTTPError(error)
            } catch {
                lastError = error
                if attempt < maxAttempts, Self.isRetryable(error) {
                    try await Self.backoff(attempt: attempt)
                    continue
                }
                throw error
            }
        }

        throw lastError ?? PublicDownloadError.exhaustedRetries
    }

    private static func isRetryable(_ error: Error) -> Bool {
        if let apiError = error as? PublicAPIError {
            switch apiError {
            case .rateLimited, .server, .network:
                return true
            default:
                return false
            }
        }
        if let httpError = error as? HTTPRangeDownloadError {
            switch httpError {
            case .network, .httpStatus(429), .httpStatus(500...599):
                return true
            default:
                return false
            }
        }
        return false
    }

    private static func backoff(attempt: Int) async throws {
        let seconds = min(4.0, pow(2.0, Double(attempt - 1)) * 0.5)
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func mapHTTPError(_ error: HTTPRangeDownloadError) -> Error {
        switch error {
        case .httpStatus(401), .httpStatus(403), .httpStatus(410):
            return PublicAPIError.expiredDownloadLink
        case .httpStatus(404):
            return PublicAPIError.notFound
        case .httpStatus(429):
            return PublicAPIError.rateLimited
        case .httpStatus(let status) where status >= 500:
            return PublicAPIError.server(L10n.f("Response code %lld.", status))
        case .httpStatus(let status):
            return PublicAPIError.server(L10n.f("Response code %lld.", status))
        case .redirectBlocked:
            return PublicAPIError.redirectBlocked
        case .rangeNotSatisfiable:
            return PublicDownloadError.rangeNotSatisfiable
        case .invalidResponse:
            return PublicAPIError.invalidResponse
        case .network(let message):
            return PublicAPIError.network(message)
        case .writeFailed(let message):
            return PublicDownloadError.writeFailed(message)
        case .cancelled:
            return CancellationError()
        }
    }

    private static func fileSize(at url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private static func partialURL(for destination: URL) -> URL {
        destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).downdone-part")
    }

    private static func finalize(partialURL: URL, destination: URL, allowOverwrite: Bool) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) {
            guard allowOverwrite else {
                throw PublicDownloadConflict.destinationExists
            }
            try manager.removeItem(at: destination)
        }
        try manager.moveItem(at: partialURL, to: destination)
    }
}

private struct PlannedPublicFile {
    let apiPath: String
    let relativePath: String
    let size: Int64?
}

private struct LocalPathAllocator {
    private var usedByDirectory: [String: Set<String>] = [:]

    mutating func allocate(parent: String, name: String) -> String {
        var used = usedByDirectory[parent, default: []]
        let localName = PublicURLPolicy.uniqueLocalName(name, usedNames: &used)
        usedByDirectory[parent] = used
        return parent.isEmpty ? localName : "\(parent)/\(localName)"
    }
}

private func normalizedAPIPath(_ path: String) -> String {
    if path.isEmpty { return "/" }
    return path.hasPrefix("/") ? path : "/" + path
}

private func joinedAPIPath(_ parent: String, _ name: String) -> String {
    let base = normalizedAPIPath(parent).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    return base.isEmpty ? "/\(name)" : "/\(base)/\(name)"
}

enum PublicDownloadConflict: LocalizedError {
    case destinationExists

    var errorDescription: String? {
        switch self {
        case .destinationExists:
            L10n.t("File already exists. Download was not started without overwrite permission.")
        }
    }
}

enum PublicDownloadError: LocalizedError {
    case rangeNotSatisfiable
    case writeFailed(String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case exhaustedRetries

    var errorDescription: String? {
        switch self {
        case .rangeNotSatisfiable:
            L10n.t("The server did not allow resuming the download from the current position.")
        case .writeFailed(let details):
            L10n.f("Could not write file: %@", details)
        case .sizeMismatch(let expected, let actual):
            L10n.f("Downloaded file size mismatch: expected %lld, got %lld.", expected, actual)
        case .exhaustedRetries:
            L10n.t("Could not download the file after several attempts.")
        }
    }
}

// MARK: - HTTP Range downloader

enum HTTPRangeDownloadError: Error, Sendable {
    case cancelled
    case network(String)
    case httpStatus(Int)
    case invalidResponse
    case redirectBlocked
    case writeFailed(String)
    case rangeNotSatisfiable
}

final class HTTPRangeDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let partialURL: URL
    private let expectedTotal: Int64?
    private let onProgress: @Sendable (Int64) -> Void

    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var fileHandle: FileHandle?
    private var continuation: CheckedContinuation<Int64, Error>?
    private var currentOffset: Int64 = 0
    private var responseAccepted = false
    private var failure: Error?
    private var finished = false
    private var cancelled = false
    private var redirectCount = 0
    private var lastProgressAt = Date.distantPast

    init(
        url: URL,
        partialURL: URL,
        expectedTotal: Int64?,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) throws {
        self.url = url
        self.partialURL = partialURL
        self.expectedTotal = expectedTotal
        self.onProgress = onProgress
        super.init()

        if !FileManager.default.fileExists(atPath: partialURL.path) {
            let created = FileManager.default.createFile(
                atPath: partialURL.path,
                contents: Data(),
                attributes: [.posixPermissions: 0o600]
            )
            guard created else {
                throw HTTPRangeDownloadError.writeFailed(L10n.t("Could not create temporary file."))
            }
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: partialURL.path
        )
    }

    func start() async throws -> Int64 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int64, Error>) in
                do {
                    let handle = try FileHandle(forWritingTo: partialURL)
                    let offset = try handle.seekToEnd()
                    self.fileHandle = handle
                    self.currentOffset = Int64(offset)

                    if let expectedTotal, currentOffset > expectedTotal {
                        try handle.truncate(atOffset: 0)
                        try handle.seek(toOffset: 0)
                        currentOffset = 0
                    }

                    lock.lock()
                    self.continuation = continuation
                    let alreadyCancelled = self.cancelled
                    lock.unlock()

                    if alreadyCancelled {
                        finish(with: CancellationError())
                        return
                    }

                    startTask()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            cancel()
        }
    }

    private func startTask() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false

        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("DownDone/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if currentOffset > 0 {
            request.setValue("bytes=\(currentOffset)-", forHTTPHeaderField: "Range")
        }

        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
        onProgress(currentOffset)
    }

    func cancel() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard !cancelled else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            failure = HTTPRangeDownloadError.invalidResponse
            completionHandler(.cancel)
            return
        }

        if let finalURL = http.url, !PublicURLPolicy.isAllowedDownloadURL(finalURL) {
            failure = HTTPRangeDownloadError.redirectBlocked
            completionHandler(.cancel)
            return
        }

        switch http.statusCode {
        case 200:
            if currentOffset > 0 {
                do {
                    try fileHandle?.truncate(atOffset: 0)
                    try fileHandle?.seek(toOffset: 0)
                    currentOffset = 0
                    onProgress(0)
                } catch {
                    failure = HTTPRangeDownloadError.writeFailed(error.localizedDescription)
                    completionHandler(.cancel)
                    return
                }
            }
            responseAccepted = true
            completionHandler(.allow)

        case 206:
            if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
               let rangeStart = Self.rangeStart(from: contentRange),
               rangeStart != currentOffset {
                failure = HTTPRangeDownloadError.invalidResponse
                completionHandler(.cancel)
                return
            }
            responseAccepted = true
            completionHandler(.allow)

        case 416:
            if let expectedTotal, currentOffset == expectedTotal {
                responseAccepted = true
                completionHandler(.cancel)
            } else {
                failure = HTTPRangeDownloadError.rangeNotSatisfiable
                completionHandler(.cancel)
            }

        case 401, 403, 410, 404, 429, 500...599:
            failure = HTTPRangeDownloadError.httpStatus(http.statusCode)
            completionHandler(.cancel)

        case 300...399:
            failure = HTTPRangeDownloadError.redirectBlocked
            completionHandler(.cancel)

        default:
            failure = HTTPRangeDownloadError.httpStatus(http.statusCode)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !cancelled, failure == nil, responseAccepted else { return }
        guard let fileHandle else {
            failure = HTTPRangeDownloadError.writeFailed(L10n.t("File is closed."))
            dataTask.cancel()
            return
        }

        do {
            try fileHandle.write(contentsOf: data)
            currentOffset += Int64(data.count)
            let now = Date()
            if now.timeIntervalSince(lastProgressAt) >= 0.2 {
                lastProgressAt = now
                onProgress(currentOffset)
            }
        } catch {
            failure = HTTPRangeDownloadError.writeFailed(error.localizedDescription)
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let failure {
            finish(with: failure)
            return
        }

        if let error {
            if (error as? URLError)?.code == .cancelled || cancelled {
                finish(with: CancellationError())
            } else {
                finish(with: HTTPRangeDownloadError.network(error.localizedDescription))
            }
            return
        }

        if !responseAccepted {
            finish(with: HTTPRangeDownloadError.invalidResponse)
            return
        }

        onProgress(currentOffset)
        finish(with: nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let targetURL = request.url,
              PublicURLPolicy.isAllowedDownloadURL(targetURL),
              redirectCount < 5 else {
            failure = HTTPRangeDownloadError.redirectBlocked
            completionHandler(nil)
            return
        }
        redirectCount += 1
        completionHandler(request)
    }

    private func finish(with error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let finalOffset = currentOffset
        let handle = fileHandle
        fileHandle = nil
        lock.unlock()

        try? handle?.close()
        session?.finishTasksAndInvalidate()
        session = nil

        guard let continuation else { return }
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(returning: finalOffset)
        }
    }

    private static func rangeStart(from value: String) -> Int64? {
        // bytes 0-1023/12345
        guard value.hasPrefix("bytes "),
              let rangePart = value.split(separator: "/").first else {
            return nil
        }
        let parts = rangePart.dropFirst("bytes ".count).split(separator: "-", maxSplits: 1)
        guard let first = parts.first else { return nil }
        return Int64(first.trimmingCharacters(in: .whitespaces))
    }
}
