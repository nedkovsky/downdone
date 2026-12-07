import Darwin
import Foundation
import os

// MARK: - Замеры производительности

struct MediaPerformanceSample: Sendable, Equatable {
    let operation: String
    let milliseconds: Double
}

/// Лёгкая диагностика этапов медиаопераций (этап 9A.1).
///
/// Использует монотонные часы (`DispatchTime.uptimeNanoseconds`) и пишет
/// только названия операций и длительности. URL, cookies, токены, заголовки
/// и ответы yt-dlp сюда не передаются: имя операции фильтруется по
/// безопасному алфавиту, поэтому случайно попавший URL не сохранится.
/// Публикуется через unified logging (subsystem/category ниже), а не через
/// отдельный экран производительности.
final class MediaPerformanceTrace: @unchecked Sendable {
    static let subsystem = "com.denbych.DownDone"
    static let category = "media-performance"
    private static let logger = Logger(subsystem: subsystem, category: category)

    /// Текущая трасса задачи: позволяет resolver'у и сервису писать
    /// этапы в общий замер без изменения протокола LinkResolver.
    @TaskLocal static var current: MediaPerformanceTrace?

    let name: String
    private let startedAt: UInt64
    private var samples: [MediaPerformanceSample] = []
    private let lock = NSLock()

    init(name: String) {
        self.name = Self.sanitized(name)
        self.startedAt = Self.now()
    }

    static func now() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    func checkpoint() -> UInt64 {
        Self.now()
    }

    func record(_ operation: String, since checkpoint: UInt64) {
        let now = Self.now()
        let elapsed = now >= checkpoint ? now - checkpoint : 0
        record(operation, milliseconds: Double(elapsed) / 1_000_000)
    }

    /// Длительность от начала трассы.
    func record(_ operation: String) {
        record(operation, since: startedAt)
    }

    func record(_ operation: String, milliseconds: Double) {
        let sample = MediaPerformanceSample(
            operation: Self.sanitized(operation),
            milliseconds: max(0, milliseconds)
        )
        lock.lock()
        if samples.count < 128 {
            samples.append(sample)
        }
        lock.unlock()
    }

    func snapshot() -> [MediaPerformanceSample] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    var totalMilliseconds: Double {
        Double(Self.now() >= startedAt ? Self.now() - startedAt : 0) / 1_000_000
    }

    /// Безопасная строка для unified logging и тестов.
    func summaryLine() -> String {
        let parts = snapshot().map {
            "\($0.operation)=\(Self.format($0.milliseconds))ms"
        }
        return "media-performance name=\(name) total=\(Self.format(totalMilliseconds))ms "
            + parts.joined(separator: " ")
    }

    func logSummary() {
        Self.logger.debug("\(self.summaryLine(), privacy: .public)")
    }

    private static func format(_ milliseconds: Double) -> String {
        String(format: "%.1f", milliseconds)
    }

    /// Оставляет буквы, цифры, точку, дефис и подчёркивание до первого
    /// постороннего символа. Символы `:`, `/`, `?`, `=`, `&` обрывают имя,
    /// поэтому URL и query не попадут в лог даже частично.
    private static func sanitized(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "._-"))
        let filtered = value.unicodeScalars.prefix { allowed.contains($0) }
        let result = String(String.UnicodeScalarView(filtered.prefix(64)))
        return result.isEmpty ? "operation" : result
    }
}

/// Одноразовый флаг для событий из фоновых потоков ProcessRunner.
final class MediaEventFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    /// true возвращается только при первом вызове.
    func first() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !fired else { return false }
        fired = true
        return true
    }
}

// MARK: - Инструменты

/// Абсолютные пути к встроенным компонентам. Приложение никогда не
/// полагается на PATH и не ищет yt-dlp/ffmpeg в Homebrew.
struct MediaToolPaths: Sendable, Equatable {
    let ytDlp: URL
    let ffmpeg: URL
    let ffprobe: URL
    let quickJS: URL?

    var helpersDirectory: URL {
        ffmpeg.deletingLastPathComponent()
    }
}

protocol MediaToolProviding: Sendable {
    func tools() -> MediaToolPaths?
}

struct StaticMediaTools: MediaToolProviding {
    let paths: MediaToolPaths?
    func tools() -> MediaToolPaths? { paths }
}

/// Пути из DependencyManager (встроенные → пользовательские → системные).
/// Валидация уже выполнена при старте; syncCandidateURL не запускает процессы.
struct DependencyManagerMediaTools: MediaToolProviding {
    func tools() -> MediaToolPaths? {
        let manager = DependencyManager.shared
        guard let ytDlp = manager.syncCandidateURL(for: .ytDlp),
              let ffmpeg = manager.syncCandidateURL(for: .ffmpeg),
              let ffprobe = manager.syncCandidateURL(for: .ffprobe) else {
            return nil
        }
        return MediaToolPaths(
            ytDlp: ytDlp,
            ffmpeg: ffmpeg,
            ffprobe: ffprobe,
            quickJS: manager.syncCandidateURL(for: .quickJS)
        )
    }
}

// MARK: - Сетевая политика

/// Ограничивает сетевые сокеты yt-dlp и запущенных им дочерних процессов.
enum MediaNetworkSandbox {
    static let executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")

    static func arguments(executable: URL, proxyPort: UInt16, arguments: [String]) -> [String] {
        let profile = """
        (version 1)
        (allow default)
        (deny network*)
        (allow network-outbound (remote tcp "localhost:\(proxyPort)"))
        """
        return ["-p", profile, executable.path] + arguments
    }
}

/// Проверка входных URL: только http/https, только известные медиаплатформы,
/// без localhost/частных адресов. HTTP-прокси отдельно проверяет адрес
/// назначения при каждом подключении yt-dlp.
enum MediaURLPolicy {
    static func isPotentiallyAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty,
              !host.hasSuffix("."),
              MediaPlatform.detect(from: url) != nil else {
            return false
        }
        if let port = url.port, port != 80, port != 443 { return false }
        return !isPrivateLiteral(host)
    }

    /// HTTPS-ресурс без привязки к медиаплатформе (обложки). Проверяются
    /// схема, отсутствие userinfo/нестандартного порта и частных адресов.
    static func isPublicHTTPS(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty,
              !host.hasSuffix(".") else {
            return false
        }
        if let port = url.port, port != 443 { return false }
        return !isPrivateLiteral(host)
    }

    static func validatePublicHTTPS(_ url: URL) async throws {
        guard isPublicHTTPS(url), let host = url.host else {
            throw MediaError.invalidURL
        }
        let addresses = await Task.detached(priority: .utility) {
            resolve(host: host)
        }.value
        guard !addresses.isEmpty else { throw MediaError.invalidURL }
        for address in addresses where isPrivateAddress(address) {
            throw MediaError.invalidURL
        }
    }

    static func validate(_ url: URL) async throws {
        guard isPotentiallyAllowed(url) else {
            throw MediaError.unsupportedPlatform
        }
        guard let host = url.host else { throw MediaError.invalidURL }

        let addresses = await Task.detached(priority: .utility) {
            resolve(host: host)
        }.value

        guard !addresses.isEmpty else {
            throw MediaError.downloadFailed(
                L10n.f("Could not resolve domain %@. Check your connection.", host)
            )
        }
        for address in addresses where isPrivateAddress(address) {
            throw MediaError.invalidURL
        }
    }

    static func isPrivateLiteral(_ host: String) -> Bool {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 { return isPrivateIPv4(ipv4) }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 { return isPrivateIPv6(ipv6) }
        return host == "localhost" || host.hasSuffix(".local")
    }

    static func isPrivateAddress(_ text: String) -> Bool {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, text, &ipv4) == 1 { return isPrivateIPv4(ipv4) }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, text, &ipv6) == 1 { return isPrivateIPv6(ipv6) }
        return true
    }

    private static func isPrivateIPv4(_ address: in_addr) -> Bool {
        let value = UInt32(bigEndian: address.s_addr)
        let first = UInt8((value >> 24) & 0xFF)
        let second = UInt8((value >> 16) & 0xFF)
        if first == 0 || first == 10 || first == 127 { return true }
        if first == 169 && second == 254 { return true }
        if first == 172 && (16...31).contains(second) { return true }
        if first == 192 && second == 168 { return true }
        if first == 100 && (64...127).contains(second) { return true }
        if first >= 224 { return true }
        return false
    }

    private static func isPrivateIPv6(_ address: in6_addr) -> Bool {
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        guard bytes.count == 16 else { return true }
        if bytes.allSatisfy({ $0 == 0 }) { return true } // ::
        if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes.last == 1 { return true } // ::1
        if (bytes[0] & 0xFE) == 0xFC { return true } // fc00::/7
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true } // fe80::/10
        if bytes[0] == 0xFF { return true } // multicast
        // ::ffff:a.b.c.d
        if bytes.prefix(10).allSatisfy({ $0 == 0 }),
           bytes[10] == 0xFF, bytes[11] == 0xFF {
            var v4 = in_addr()
            let raw = Array(bytes[12...15])
            withUnsafeMutableBytes(of: &v4) { $0.copyBytes(from: raw) }
            return isPrivateIPv4(v4)
        }
        return false
    }

    private static func resolve(host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let head = result else {
            return []
        }
        defer { freeaddrinfo(head) }

        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let item = cursor {
            if let raw = item.pointee.ai_addr {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    raw,
                    socklen_t(item.pointee.ai_addrlen),
                    &buffer,
                    socklen_t(buffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                ) == 0 {
                    let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                    addresses.append(String(decoding: bytes, as: UTF8.self))
                }
            }
            cursor = item.pointee.ai_next
        }
        return addresses
    }
}

// MARK: - Прогресс

struct MediaProgressEvent: Sendable, Equatable {
    let stage: DownloadStage
    let bytes: Int64
    let totalBytes: Int64?
    let speed: Double?
    let eta: TimeInterval?
    let indeterminate: Bool
}

/// Разбирает строки `--progress-template` / `--print` yt-dlp. Никакого
/// парсинга человекочитаемого прогресса: только JSON-поля.
final class MediaProgressTracker: @unchecked Sendable {
    private let videoFormatID: String?
    private let audioFormatID: String?
    private let knownTotal: Int64?
    private let mode: MediaMode

    private var lastFilename: String?
    private var lastTotal: Int64 = 0
    private var completedBase: Int64 = 0
    private var lastBytes: Int64 = 0
    private var lastSpeed: Double?
    private var lastEta: TimeInterval?

    init(
        videoFormatID: String?,
        audioFormatID: String?,
        knownTotal: Int64?,
        mode: MediaMode = .video
    ) {
        self.videoFormatID = videoFormatID
        self.audioFormatID = audioFormatID
        self.knownTotal = knownTotal.flatMap { $0 > 0 ? $0 : nil }
        self.mode = mode
    }

    func consume(line: String) -> MediaProgressEvent? {
        if line.hasPrefix("DD_PROGRESS ") {
            return consumeProgress(String(line.dropFirst("DD_PROGRESS ".count)))
        }
        if line.hasPrefix("DD_PP ") {
            return consumePostprocess(String(line.dropFirst("DD_PP ".count)))
        }
        if line.hasPrefix("DD_STAGE ") {
            return MediaProgressEvent(
                stage: .downloading,
                bytes: completedBase + lastTotal,
                totalBytes: knownTotal,
                speed: nil,
                eta: nil,
                indeterminate: false
            )
        }
        if line.hasPrefix("DD_FILE ") {
            return MediaProgressEvent(
                stage: .finishing,
                bytes: completedBase + lastTotal,
                totalBytes: knownTotal,
                speed: nil,
                eta: nil,
                indeterminate: true
            )
        }
        return nil
    }

    private func consumeProgress(_ json: String) -> MediaProgressEvent? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let filename = object["filename"] as? String
        if let filename, filename != lastFilename {
            if lastFilename != nil {
                completedBase += lastTotal
            }
            lastFilename = filename
            lastTotal = 0
        }

        let status = (object["status"] as? String)?.lowercased()
        let total = int64(object["total_bytes"])
            ?? int64(object["total_bytes_estimate"])
            ?? int64(object["total"])
        if let total, total > lastTotal { lastTotal = total }

        let downloaded = int64(object["downloaded_bytes"])
            ?? int64(object["downloaded"])
            ?? 0
        lastBytes = max(0, downloaded)
        lastSpeed = double(object["speed"]).flatMap { $0 > 0 ? $0 : nil }
        lastEta = double(object["eta"])

        let stage = stageFor(filename: filename)
        let overallTotal = knownTotal ?? ((lastTotal > 0) ? completedBase + lastTotal : nil)
        let overallBytes = completedBase + lastBytes

        if status == "finished" {
            // Не прибавляем здесь: смена filename прибавит lastTotal один раз.
            return MediaProgressEvent(
                stage: stage,
                bytes: overallTotal ?? completedBase + lastTotal,
                totalBytes: overallTotal,
                speed: lastSpeed,
                eta: 0,
                indeterminate: overallTotal == nil
            )
        }

        return MediaProgressEvent(
            stage: stage,
            bytes: overallBytes,
            totalBytes: overallTotal,
            speed: lastSpeed,
            eta: lastEta,
            indeterminate: overallTotal == nil
        )
    }

    private func consumePostprocess(_ json: String) -> MediaProgressEvent? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let postprocessor = (object["postprocessor"] as? String)?.lowercased() ?? ""
        let stage: DownloadStage
        if postprocessor.contains("merge") || postprocessor.contains("remux") {
            stage = .merging
        } else if postprocessor.contains("extractaudio")
            || postprocessor.contains("convert")
            || postprocessor.contains("audio") {
            stage = .converting
        } else {
            stage = .finishing
        }
        return MediaProgressEvent(
            stage: stage,
            bytes: 0,
            totalBytes: nil,
            speed: nil,
            eta: nil,
            indeterminate: true
        )
    }

    private func stageFor(filename: String?) -> DownloadStage {
        if mode == .audio { return .downloadingAudio }
        guard let filename else { return .downloading }
        if let videoFormatID, filename.contains(".f\(videoFormatID).") {
            return .downloadingVideo
        }
        if let audioFormatID, filename.contains(".f\(audioFormatID).") {
            return .downloadingAudio
        }
        return .downloading
    }

    private func int64(_ value: Any?) -> Int64? {
        switch value {
        case let value as Int64: return value
        case let value as Int: return Int64(value)
        case let value as Double: return Int64(value)
        case let value as NSNumber: return value.int64Value
        case let value as String: return Int64(value)
        default: return nil
        }
    }

    private func double(_ value: Any?) -> Double? {
        switch value {
        case let value as Double: return value
        case let value as Int: return Double(value)
        case let value as NSNumber: return value.doubleValue
        case let value as String: return Double(value)
        default: return nil
        }
    }
}

/// Накопитель строк: stdout приходит кусками произвольной длины.
final class LineAccumulator: @unchecked Sendable {
    private var buffer = ""

    func consume(_ text: String) -> [String] {
        buffer += text
        var lines: [String] = []
        while let index = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<index])
            lines.append(line)
            buffer.removeSubrange(buffer.startIndex...index)
        }
        return lines
    }

    func flush() -> [String] {
        defer { buffer = "" }
        return buffer.isEmpty ? [] : [buffer]
    }
}

/// Накопитель строк на уровне байтов. Нужен для живого потока: граница
/// чтения pipe может разрезать многобайтовый UTF-8 символ (например,
/// кириллицу в названии). Декодирование выполняется только для целой
/// строки, поэтому JSON `DD_FILE` не повреждается.
final class DataLineAccumulator: @unchecked Sendable {
    private var buffer = Data()

    func consume(_ data: Data) -> [String] {
        buffer.append(data)
        var lines: [String] = []
        while let index = buffer.firstIndex(of: 0x0A) {
            let lineData = Data(buffer[buffer.startIndex..<index])
            lines.append(Self.decode(lineData))
            buffer.removeSubrange(buffer.startIndex...index)
        }
        return lines
    }

    func flush() -> [String] {
        defer { buffer.removeAll(keepingCapacity: false) }
        return buffer.isEmpty ? [] : [Self.decode(buffer)]
    }

    private static func decode(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Итоговый файл

struct MediaToolOutput: Sendable, Equatable {
    let filePath: String
    let title: String?
    let uploader: String?
    let width: Int?
    let height: Int?
    let duration: Double?
    let ext: String?
}

enum MediaOutputParser {
    static func parse(line: String) -> MediaToolOutput? {
        guard line.hasPrefix("DD_FILE ") else { return nil }
        let json = String(line.dropFirst("DD_FILE ".count))
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = object["filepath"] as? String,
              !path.isEmpty else {
            return nil
        }
        return MediaToolOutput(
            filePath: path,
            title: object["title"] as? String,
            uploader: object["uploader"] as? String,
            width: intValue(object["width"]),
            height: intValue(object["height"]),
            duration: doubleValue(object["duration"]),
            ext: object["ext"] as? String
        )
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let value as Int: return value
        case let value as NSNumber: return value.intValue
        default: return nil
        }
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let value as Double: return value
        case let value as NSNumber: return value.doubleValue
        default: return nil
        }
    }
}

/// Потокобезопасное состояние разбора stdout yt-dlp.
private final class DownloadOutputState: @unchecked Sendable {
    private let lock = NSLock()
    private let accumulator = DataLineAccumulator()
    private let tracker: MediaProgressTracker
    private var output: MediaToolOutput?

    init(tracker: MediaProgressTracker) {
        self.tracker = tracker
    }

    func consume(_ data: Data) -> [MediaProgressEvent] {
        lock.lock()
        let lines = accumulator.consume(data)
        let events = process(lines)
        lock.unlock()
        return events
    }

    func flush() -> [MediaProgressEvent] {
        lock.lock()
        let events = process(accumulator.flush())
        lock.unlock()
        return events
    }

    func toolOutput() -> MediaToolOutput? {
        lock.lock()
        defer { lock.unlock() }
        return output
    }

    private func process(_ lines: [String]) -> [MediaProgressEvent] {
        var events: [MediaProgressEvent] = []
        for line in lines {
            if let parsed = MediaOutputParser.parse(line: line) {
                output = parsed
            }
            if let event = tracker.consume(line: line) {
                events.append(event)
            }
        }
        return events
    }
}

// MARK: - Сервис

struct MediaDownloadResult: Sendable, Equatable {
    let toolOutput: MediaToolOutput
}

/// Запуск встроенного yt-dlp: только массив аргументов, без shell,
/// без пользовательских конфигов и плагинов, с ограничением вывода.
final class YTDLPService: @unchecked Sendable {
    static let metadataOutputLimit = 16 * 1024 * 1024
    static let downloadOutputLimit = 32 * 1024 * 1024

    private let toolsProvider: any MediaToolProviding
    private let cookieProvider: any MediaCookieProviding
    private let runner: ProcessRunner

    init(
        toolsProvider: any MediaToolProviding = DependencyManagerMediaTools(),
        cookieProvider: any MediaCookieProviding = MediaCookieStore(),
        runner: ProcessRunner = .shared
    ) {
        self.toolsProvider = toolsProvider
        self.cookieProvider = cookieProvider
        self.runner = runner
    }

    func tools() throws -> MediaToolPaths {
        guard let tools = toolsProvider.tools() else {
            throw MediaError.toolUnavailable("yt-dlp / FFmpeg")
        }
        return tools
    }

    // MARK: Metadata

    func metadata(for url: URL, platform: MediaPlatform) async throws -> MediaMetadata {
        try await metadata(for: url, platform: platform, trace: nil)
    }

    func metadata(
        for url: URL,
        platform: MediaPlatform,
        trace: MediaPerformanceTrace? = nil
    ) async throws -> MediaMetadata {
        let trace = trace ?? MediaPerformanceTrace.current
        let data = try await metadataJSON(for: url, platform: platform, trace: trace)
        let parseStart = trace?.checkpoint()
        let metadata = try MediaMetadataParser.parse(data: data, requestedURL: url, platform: platform)
        if let parseStart { trace?.record("metadata.parse", since: parseStart) }
        return metadata
    }

    func metadataJSON(
        for url: URL,
        platform: MediaPlatform,
        collectionStart: Int? = nil,
        trace: MediaPerformanceTrace? = nil
    ) async throws -> Data {
        let trace = trace ?? MediaPerformanceTrace.current
            ?? MediaPerformanceTrace(name: "media-metadata")
        let totalStart = trace.checkpoint()
        defer {
            trace.record("metadata.total", since: totalStart)
            trace.logSummary()
        }

        let toolsStart = trace.checkpoint()
        let tools = try tools()
        trace.record("metadata.tools", since: toolsStart)

        let policyStart = trace.checkpoint()
        try await MediaURLPolicy.validate(url)
        trace.record("metadata.urlPolicy", since: policyStart)

        let environmentStart = trace.checkpoint()
        let proxy = try await Aria2SafeProxy.start(restrictToStandardPorts: true)
        defer { proxy.stop() }
        let environment = try Self.makeEnvironment(tools: tools, proxyURL: proxy.proxyURL)
        defer { Self.removeEnvironment(environment) }
        trace.record("metadata.environment", since: environmentStart)

        var arguments = Self.commonArguments(tools: tools, proxyURL: proxy.proxyURL)
        if let start = collectionStart {
            arguments += ["--flat-playlist", "--playlist-items", "\(start):\(start + MediaCollection.pageSize)"]
        }
        arguments += [
            "--skip-download",
            "--dump-single-json",
            "--no-progress",
            "--",
            url.absoluteString
        ]

        let processStart = trace.checkpoint()
        let firstOutput = MediaEventFlag()
        let result: ProcessResult
        do {
            result = try await runner.run(
                executableURL: MediaNetworkSandbox.executableURL,
                arguments: MediaNetworkSandbox.arguments(executable: tools.ytDlp, proxyPort: proxy.port, arguments: arguments),
                timeout: 90,
                environment: environment.variables,
                outputLimit: Self.metadataOutputLimit,
                terminateProcessTree: true,
                onProcessStarted: { _ in
                    trace.record("metadata.processStart", since: processStart)
                },
                onOutput: { stream, _ in
                    guard stream == .stdout, firstOutput.first() else { return }
                    trace.record("metadata.firstOutput", since: processStart)
                }
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ProcessRunnerError {
            switch error {
            case .launchFailed: throw MediaError.unavailable(error.localizedDescription)
            case .outputLimitExceeded: throw MediaError.metadataInvalid
            }
        } catch {
            throw MediaError.metadataInvalid
        }
        trace.record("metadata.ytdlpTotal", since: processStart)

        if result.timedOut {
            throw MediaError.unavailable(L10n.t("Server did not respond within 90 seconds."))
        }
        guard result.exitCode == 0 else {
            throw MediaErrorClassifier.classify(
                stderr: result.stderrText,
                stdout: result.stdoutText,
                platform: platform
            )
        }

        let data = result.stdout
        guard data.count <= Self.metadataOutputLimit else {
            throw MediaError.metadataInvalid
        }
        return data
    }

    // MARK: Download

    func download(
        url: URL,
        platform: MediaPlatform,
        metadata: MediaMetadata,
        selection: MediaFormatSelection,
        options: MediaDownloadOptions,
        workingDirectory: URL,
        trace: MediaPerformanceTrace? = nil,
        progress: @escaping @Sendable (MediaProgressEvent) -> Void
    ) async throws -> MediaDownloadResult {
        let trace = trace ?? MediaPerformanceTrace(name: "media-download")
        let totalStart = trace.checkpoint()
        defer {
            trace.record("download.total", since: totalStart)
            trace.logSummary()
        }

        let toolsStart = trace.checkpoint()
        let tools = try tools()
        trace.record("download.tools", since: toolsStart)

        let policyStart = trace.checkpoint()
        try await MediaURLPolicy.validate(url)
        trace.record("download.urlPolicy", since: policyStart)

        let directoryStart = trace.checkpoint()
        try SecureFiles.ensurePrivateDirectory(workingDirectory)
        trace.record("download.workdir", since: directoryStart)
        MediaWorkingDirectoryRegistry.activate(workingDirectory)
        defer { MediaWorkingDirectoryRegistry.deactivate(workingDirectory) }

        let environmentStart = trace.checkpoint()
        let proxy = try await Aria2SafeProxy.start(restrictToStandardPorts: true)
        defer { proxy.stop() }
        let environment = try Self.makeEnvironment(tools: tools, proxyURL: proxy.proxyURL)
        defer { Self.removeEnvironment(environment) }
        trace.record("download.environment", since: environmentStart)

        let cookiesStart = trace.checkpoint()
        var cookieFile: URL?
        if let cookies = try cookieProvider.cookies(for: platform), !cookies.isEmpty {
            cookieFile = try MediaCookieStore.writeTemporaryFile(
                cookies: cookies,
                in: workingDirectory
            )
        }
        trace.record("download.cookies", since: cookiesStart)
        defer {
            if let cookieFile { try? FileManager.default.removeItem(at: cookieFile) }
        }

        let arguments = Self.downloadArguments(
            url: url,
            selection: selection,
            options: options,
            tools: tools,
            proxyURL: proxy.proxyURL,
            workingDirectory: workingDirectory,
            cookieFile: cookieFile,
            isLive: metadata.isLive
        )

        let outputState = DownloadOutputState(
            tracker: MediaProgressTracker(
                videoFormatID: selection.videoFormat?.formatID,
                audioFormatID: selection.audioFormat?.formatID,
                knownTotal: metadata.isLive ? nil : selection.estimatedSize,
                mode: options.mode
            )
        )

        let processStart = trace.checkpoint()
        let firstProgress = MediaEventFlag()
        let firstPostprocess = MediaEventFlag()
        let result: ProcessResult
        do {
            result = try await runner.run(
                executableURL: MediaNetworkSandbox.executableURL,
                arguments: MediaNetworkSandbox.arguments(executable: tools.ytDlp, proxyPort: proxy.port, arguments: arguments),
                timeout: metadata.isLive ? TimeInterval(options.boundedLiveMinutes * 60 + 300) : 24 * 60 * 60,
                environment: environment.variables,
                outputLimit: Self.downloadOutputLimit,
                terminateProcessTree: true,
                onProcessStarted: { _ in
                    trace.record("download.processStart", since: processStart)
                },
                onOutput: { stream, data in
                    guard stream == .stdout else { return }
                    let events = outputState.consume(data)
                    for event in events {
                        if event.stage == .downloading
                            || event.stage == .downloadingVideo
                            || event.stage == .downloadingAudio,
                           firstProgress.first() {
                            trace.record("download.firstProgress", since: processStart)
                        }
                        if event.stage == .merging || event.stage == .converting,
                           firstPostprocess.first() {
                            trace.record("download.firstPostprocess", since: processStart)
                        }
                        progress(event)
                    }
                }
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ProcessRunnerError {
            if case .outputLimitExceeded = error {
                throw MediaError.downloadFailed(
                    L10n.t("yt-dlp output exceeded the allowed limit; process stopped.")
                )
            }
            throw MediaError.downloadFailed(error.localizedDescription)
        } catch {
            throw MediaError.downloadFailed(error.localizedDescription)
        }
        trace.record("download.ytdlpTotal", since: processStart)

        // Остаток буфера (последняя строка без перевода строки).
        for event in outputState.flush() {
            progress(event)
        }

        if result.timedOut {
            throw MediaError.downloadFailed(
                L10n.t("Download exceeded the allowed time limit and was stopped.")
            )
        }
        guard result.exitCode == 0 else {
            throw MediaErrorClassifier.classify(
                stderr: result.stderrText,
                stdout: result.stdoutText,
                platform: platform
            )
        }
        guard let output = outputState.toolOutput() else {
            throw MediaError.outputMissing
        }
        return MediaDownloadResult(toolOutput: output)
    }

    // MARK: Arguments

    /// Полный набор аргументов скачивания. Выделен отдельно, чтобы
    /// verify-9a проверял безопасность и состав без запуска сети.
    static func downloadArguments(
        url: URL,
        selection: MediaFormatSelection,
        options: MediaDownloadOptions,
        tools: MediaToolPaths,
        proxyURL: String,
        workingDirectory: URL,
        cookieFile: URL?,
        isLive: Bool = false
    ) -> [String] {
        var arguments = commonArguments(tools: tools, proxyURL: proxyURL, live: isLive)
        arguments += [
            "--no-quiet",
            "--newline",
            "--no-colors",
            "--no-simulate",
            "--no-overwrites",
            isLive ? "--no-continue" : "--continue",
            "--paths", workingDirectory.path,
            "--output", "source.%(ext)s",
            "--format", selection.formatExpression,
            "--progress-template", "download:DD_PROGRESS %(progress)j",
            "--progress-template", "postprocess:DD_PP %(progress)j",
            "--print", "before_dl:DD_STAGE downloading",
            "--print", "after_move:DD_FILE %(.{filepath,title,uploader,width,height,duration,ext})j"
        ]
        if !isLive {
            // Abort VOD HLS/DASH downloads instead of silently skipping unavailable fragments.
            arguments.append("--abort-on-unavailable-fragment")
        }

        if isLive {
            // Do not pass -xerror to ffmpeg here: with -live_start_index -2 -dts_delta_threshold 1,
            // ffmpeg treats benign initial DTS adjustments on healthy HLS streams as fatal (exit 234).
            arguments += ["--no-live-from-start", "--no-hls-use-mpegts",
                          "--downloader-args", "ffmpeg_o:-t \(options.boundedLiveMinutes * 60)"]
            let selectedFormats = [selection.videoFormat, selection.audioFormat].compactMap { $0 }
            if !selectedFormats.isEmpty && selectedFormats.allSatisfy(\.isHLS) {
                // Rebase timestamps when reading near the edge of a rolling HLS window.
                arguments += ["--downloader-args", "ffmpeg_i:-live_start_index -2 -dts_delta_threshold 1"]
            }
        }
        if let language = options.subtitleLanguage, MediaLanguage.isValid(language) {
            arguments += [
                "--write-subs", "--write-auto-subs", "--sub-langs", language,
                "--sub-format", "srt/vtt/ass/ttml", "--convert-subs", "srt",
                "--output", "subtitle:captions.%(ext)s"
            ]
        }
        if options.saveCover {
            arguments += ["--write-thumbnail", "--convert-thumbnails", "jpg", "--output", "thumbnail:cover.%(ext)s"]
        }
        if let cookieFile {
            arguments += ["--cookies", cookieFile.path]
        }

        switch options.mode {
        case .video:
            if let container = selection.outputContainer, container != .auto {
                arguments += ["--merge-output-format", container.rawValue]
                if selection.requiresRemux || selection.videoFormat?.ext != container.rawValue {
                    arguments += ["--remux-video", container.rawValue]
                }
                if container == .mp4 {
                    arguments += ["--ppa", "Merger:-movflags +faststart"]
                }
            }
        case .audio:
            switch options.audioFormat {
            case .original:
                break
            case .mp3:
                arguments += [
                    "--extract-audio",
                    "--audio-format", "mp3",
                    "--audio-quality", "\(options.mp3Bitrate)K"
                ]
            case .m4a:
                if selection.requiresAudioConversion {
                    arguments += [
                        "--extract-audio",
                        "--audio-format", "m4a",
                        "--audio-quality", "0"
                    ]
                }
            case .flac:
                arguments += ["--extract-audio", "--audio-format", "flac"]
            case .wav:
                var waveArguments = "-rf64 auto"
                if options.wavSampleRate != .source {
                    waveArguments += " -ar \(options.wavSampleRate.rawValue)"
                }
                if options.wavChannels != .source {
                    waveArguments += " -ac \(options.wavChannels.rawValue)"
                }
                arguments += [
                    "--extract-audio", "--audio-format", "wav",
                    "--ppa", "ExtractAudio+ffmpeg_o:\(waveArguments)"
                ]
            }
        }

        arguments += ["--", url.absoluteString]
        return arguments
    }

    static func commonArguments(tools: MediaToolPaths, proxyURL: String, live: Bool = false) -> [String] {
        var arguments = [
            "--ignore-config",
            "--no-config-locations",
            "--no-plugin-dirs",
            "--no-remote-components",
            "--no-cache-dir",
            "--no-playlist",
            "--no-warnings",
            "--no-mark-watched",
            "--proxy", proxyURL,
            "--geo-verification-proxy", proxyURL,
            "--downloader", live ? "ffmpeg" : "native",
            "--socket-timeout", "20",
            "--retries", "3",
            "--fragment-retries", "3",
            "--ffmpeg-location", tools.helpersDirectory.path
        ]
        // Не разрешаем автоматически найденный deno/node: только встроенный
        // QuickJS. --no-js-runtimes очищает список по умолчанию.
        arguments += ["--no-js-runtimes"]
        if let quickJS = tools.quickJS {
            arguments += ["--js-runtimes", "quickjs:\(quickJS.path)"]
        }
        return arguments
    }

    private struct Environment {
        let variables: [String: String]
        let home: URL
    }

    private static func makeEnvironment(tools: MediaToolPaths, proxyURL: String) throws -> Environment {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownDone-ytdlp-\(UUID().uuidString)", isDirectory: true)
        try SecureFiles.ensurePrivateDirectory(home)
        let config = home.appendingPathComponent("config", isDirectory: true)
        let cache = home.appendingPathComponent("cache", isDirectory: true)
        try SecureFiles.ensurePrivateDirectory(config)
        try SecureFiles.ensurePrivateDirectory(cache)

        let variables: [String: String] = [
            "PATH": "\(tools.helpersDirectory.path):/usr/bin:/bin",
            "HOME": home.path,
            "XDG_CONFIG_HOME": config.path,
            "XDG_CACHE_HOME": cache.path,
            "PYTHONNOUSERSITE": "1",
            "http_proxy": proxyURL,
            "https_proxy": proxyURL,
            "no_proxy": "",
            // Без этого Python/yt-dlp буферизует stdout при запуске из
            // приложения: прогресс приходит пачками в конце загрузки.
            "PYTHONUNBUFFERED": "1",
            "NO_COLOR": "1"
        ]
        return Environment(variables: variables, home: home)
    }

    private static func removeEnvironment(_ environment: Environment) {
        try? FileManager.default.removeItem(at: environment.home)
    }
}
