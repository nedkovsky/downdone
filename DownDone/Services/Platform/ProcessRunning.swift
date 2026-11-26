import Foundation

/// Платформенная абстракция запуска внешних процессов.
///
/// macOS: `Foundation.Process` через `ProcessRunner` — аргументы массивом,
/// stdout/stderr раздельно, тайм-аут, отмена, без shell.
/// Windows (будущее): CreateProcess / Windows process APIs.
protocol ProcessRunning: Sendable {
    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        environment: [String: String]?,
        onOutput: ProcessOutputHandler?
    ) async throws -> ProcessResult
}

extension ProcessRunner: ProcessRunning {}
