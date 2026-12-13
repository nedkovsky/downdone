import Foundation
import Darwin

struct ProcessResult: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool

    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

enum ProcessStream: Sendable {
    case stdout
    case stderr
}

typealias ProcessOutputHandler = @Sendable (ProcessStream, Data) -> Void
typealias ProcessStartedHandler = @Sendable (pid_t) -> Void

enum ProcessRunnerError: LocalizedError {
    case launchFailed(String)
    case outputLimitExceeded(Int)

    var errorDescription: String? {
        switch self {
        case .launchFailed(let details):
            L10n.f("Could not launch process. %@", details)
        case .outputLimitExceeded(let limit):
            L10n.f("Process output exceeded %lld bytes and was terminated.", limit)
        }
    }
}

/// Асинхронный запуск внешних процессов с раздельным сбором stdout/stderr,
/// тайм-аутом и поддержкой отмены. Аргументы всегда передаются массивом,
/// без промежуточной shell-команды.
final class ProcessRunner: @unchecked Sendable {
    static let shared = ProcessRunner()

    private init() {}

    /// Требование протокола ProcessRunning (без дополнительных опций).
    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        environment: [String: String]?,
        onOutput: ProcessOutputHandler?
    ) async throws -> ProcessResult {
        try await run(
            executableURL: executableURL,
            arguments: arguments,
            timeout: timeout,
            environment: environment,
            outputLimit: nil,
            terminateProcessTree: false,
            onOutput: onOutput
        )
    }

    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        environment: [String: String]? = nil,
        standardInput: FileHandle? = nil,
        standardOutput: FileHandle? = nil,
        outputLimit: Int? = nil,
        terminateProcessTree: Bool = false,
        currentDirectoryURL: URL? = nil,
        onProcessStarted: ProcessStartedHandler? = nil,
        onOutput: ProcessOutputHandler? = nil
    ) async throws -> ProcessResult {
        try Task.checkCancellation()

        let execution = ProcessExecution(
            executableURL: executableURL,
            arguments: arguments,
            timeout: timeout,
            environment: environment,
            standardInput: standardInput,
            standardOutput: standardOutput,
            outputLimit: outputLimit,
            terminateProcessTree: terminateProcessTree,
            currentDirectoryURL: currentDirectoryURL,
            onProcessStarted: onProcessStarted,
            onOutput: onOutput
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProcessResult, Error>) in
                execution.start(with: continuation)
            }
        } onCancel: {
            execution.cancel()
        }
    }
}

private final class ProcessExecution: @unchecked Sendable {
    private let process = Process()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private let timeout: TimeInterval
    private let outputLimit: Int?
    private let terminateProcessTree: Bool
    private let onProcessStarted: ProcessStartedHandler?
    private let onOutput: ProcessOutputHandler?

    private var stdoutData = Data()
    private var stderrData = Data()
    private var continuation: CheckedContinuation<ProcessResult, Error>?
    private var timeoutWorkItem: DispatchWorkItem?

    private var exitCode: Int32?
    private var readersPending: Int
    private var finished = false
    private var timedOut = false
    private var cancelled = false
    private var outputLimitExceeded = false

    init(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        environment: [String: String]?,
        standardInput: FileHandle?,
        standardOutput: FileHandle?,
        outputLimit: Int?,
        terminateProcessTree: Bool,
        currentDirectoryURL: URL?,
        onProcessStarted: ProcessStartedHandler?,
        onOutput: ProcessOutputHandler?
    ) {
        self.timeout = timeout
        self.outputLimit = outputLimit
        self.terminateProcessTree = terminateProcessTree
        self.onProcessStarted = onProcessStarted
        self.onOutput = onOutput
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectoryURL
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in
                override
            }
        }
        // rclone может запросить ввод (например, пароль конфигурации).
        // Пустой stdin гарантирует, что процесс завершится ошибкой, а не зависнет.
        process.standardInput = standardInput ?? FileHandle.nullDevice
        process.standardOutput = standardOutput as Any? ?? stdoutPipe
        readersPending = standardOutput == nil ? 2 : 1
        process.standardError = stderrPipe
    }

    func start(with continuation: CheckedContinuation<ProcessResult, Error>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        lock.unlock()

        process.terminationHandler = { [weak self] finishedProcess in
            self?.processDidTerminate(exitCode: finishedProcess.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            failLaunch(ProcessRunnerError.launchFailed(error.localizedDescription))
            return
        }

        onProcessStarted?(process.processIdentifier)
        startReaders()
        scheduleTimeout()
    }

    func cancel() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        cancelled = true
        let isRunning = process.isRunning
        lock.unlock()

        if isRunning {
            if terminateProcessTree {
                Self.terminateDescendants(of: process.processIdentifier)
            }
            process.terminate()
            scheduleForceKill()
        }
    }

    /// SIGTERM всем дочерним процессам (включая ffmpeg, запущенный yt-dlp).
    /// Дочерние завершаются до родителя; обход рекурсивный с ограничением.
    /// proc_listchildpids в песочнице может вернуть EPERM, поэтому список
    /// процессов берётся через sysctl(KERN_PROC) и фильтруется по ppid.
    private static func terminateDescendants(of pid: pid_t, depth: Int = 0) {
        guard depth < 8 else { return }
        for child in childPIDs(of: pid) {
            terminateDescendants(of: child, depth: depth + 1)
            kill(child, SIGTERM)
        }
    }

    private static func childPIDs(of pid: pid_t) -> [pid_t] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else {
            return []
        }
        // Запас на процессы, появившиеся между двумя вызовами sysctl.
        size += 32 * MemoryLayout<kinfo_proc>.size
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.size)
        guard sysctl(&mib, 4, &processes, &size, nil, 0) == 0 else {
            return []
        }
        let count = min(size / MemoryLayout<kinfo_proc>.size, processes.count)
        return processes.prefix(count)
            .filter { $0.kp_eproc.e_ppid == pid }
            .map { $0.kp_proc.p_pid }
            .filter { $0 > 0 }
    }

    // MARK: - Reading output

    private func startReaders() {
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        if process.standardOutput is Pipe {
            DispatchQueue.global(qos: .utility).async { [self] in
                readAll(from: stdoutHandle, stream: .stdout)
                readerDidFinish()
            }
        }

        DispatchQueue.global(qos: .utility).async { [self] in
            readAll(from: stderrHandle, stream: .stderr)
            readerDidFinish()
        }
    }

    private func readAll(from handle: FileHandle, stream: ProcessStream) {
        // availableData возвращает уже доступные байты. read(upToCount:)
        // на pipe ждал заполнения буфера/EOF, из-за чего прогресс yt-dlp
        // приходил одним куском в конце загрузки.
        while true {
            let chunk = handle.availableData
            guard !chunk.isEmpty else { break }
            let exceeded = append(chunk, stream: stream)
            onOutput?(stream, chunk)
            if exceeded {
                exceedOutputLimit()
                break
            }
        }
    }

    private func append(_ data: Data, stream: ProcessStream) -> Bool {
        lock.lock()
        switch stream {
        case .stdout:
            stdoutData.append(data)
        case .stderr:
            stderrData.append(data)
        }
        let total = stdoutData.count + stderrData.count
        let exceeded = outputLimit.map { total > $0 } ?? false
        if exceeded {
            outputLimitExceeded = true
        }
        lock.unlock()
        return exceeded
    }

    private func exceedOutputLimit() {
        lock.lock()
        let isRunning = process.isRunning && !finished
        lock.unlock()
        guard isRunning else { return }
        process.terminate()
        scheduleForceKill()
    }

    // MARK: - Completion

    private func readerDidFinish() {
        lock.lock()
        readersPending = max(0, readersPending - 1)
        let shouldFinish = readersPending == 0 && exitCode != nil && !finished
        lock.unlock()

        if shouldFinish {
            finish()
        }
    }

    private func processDidTerminate(exitCode: Int32) {
        lock.lock()
        self.exitCode = exitCode
        let shouldFinish = readersPending == 0 && !finished
        lock.unlock()

        if shouldFinish {
            finish()
        }
    }

    private func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true

        let result = ProcessResult(
            exitCode: exitCode ?? -1,
            stdout: stdoutData,
            stderr: stderrData,
            timedOut: timedOut
        )
        let wasCancelled = cancelled
        let wasOutputLimited = outputLimitExceeded
        let continuation = self.continuation
        let timeoutWorkItem = self.timeoutWorkItem
        self.continuation = nil
        self.timeoutWorkItem = nil
        lock.unlock()

        timeoutWorkItem?.cancel()

        guard let continuation else { return }
        if wasCancelled {
            continuation.resume(throwing: CancellationError())
        } else if wasOutputLimited {
            continuation.resume(throwing: ProcessRunnerError.outputLimitExceeded(outputLimit ?? 0))
        } else {
            continuation.resume(returning: result)
        }
    }

    private func failLaunch(_ error: Error) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()

        continuation?.resume(throwing: error)
    }

    // MARK: - Timeout

    private func scheduleTimeout() {
        let item = DispatchWorkItem { [weak self] in
            self?.handleTimeout()
        }
        lock.lock()
        timeoutWorkItem = item
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + max(timeout, 1),
            execute: item
        )
    }

    private func handleTimeout() {
        lock.lock()
        let shouldTerminate = exitCode == nil && !finished
        if shouldTerminate {
            timedOut = true
        }
        lock.unlock()

        guard shouldTerminate else { return }
        if process.isRunning {
            process.terminate()
        }
        scheduleForceKill()
    }

    private func scheduleForceKill() {
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillRunning = self.exitCode == nil && !self.finished
            self.lock.unlock()

            if stillRunning {
                kill(pid, SIGKILL)
            }
        }
    }
}
