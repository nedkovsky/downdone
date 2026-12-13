import Foundation

enum RcloneConfigMode: Sendable {
    case standard
    case temporary(remoteName: String, token: String)
    /// Облачный провайдер (Google Drive, Dropbox, OneDrive): временный конфиг
    /// собирается из `RcloneRemoteConfig`; обновлённый rclone-токен,
    /// записанный в конфиг во время операции, возвращается в синхронизатор
    /// для сохранения в Keychain.
    case remote(RcloneRemoteConfig, tokenSynchronizer: (@Sendable (String) async -> Void)?)

    var remoteName: String? {
        switch self {
        case .standard: return nil
        case .temporary(let remoteName, _): return remoteName
        case .remote(let config, _): return config.remoteName
        }
    }

    var isStandard: Bool {
        if case .standard = self { return true }
        return false
    }
}

/// Работа с установленным rclone. Сервис не изменяет конфигурацию rclone,
/// не выводит её содержимое в интерфейс и не журналирует секреты.
struct RcloneService: Sendable, Equatable {
    let executableURL: URL
    var configMode: RcloneConfigMode
    var runner: ProcessRunner = .shared

    init(
        executableURL: URL,
        configMode: RcloneConfigMode = .standard,
        runner: ProcessRunner = .shared
    ) {
        self.executableURL = executableURL
        self.configMode = configMode
        self.runner = runner
    }

    static func == (lhs: RcloneService, rhs: RcloneService) -> Bool {
        lhs.executableURL == rhs.executableURL
            && lhs.configMode.isStandard == rhs.configMode.isStandard
            && lhs.configMode.remoteName == rhs.configMode.remoteName
    }

    // MARK: - Public API

    /// Возвращает версию rclone. Также используется для проверки, что выбранный файл — действительно rclone.
    func version() async throws -> String {
        let result = try await execute(["version"], timeout: 15)
        let firstLine = result.stdoutText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""

        guard firstLine.lowercased().contains("rclone v") else {
            throw RcloneError.invalidOutput(L10n.t("The selected file is not rclone."))
        }
        return firstLine
    }

    /// Список доступных remote типа `yandex`.
    ///
    /// Тип определяется через `rclone config redacted`, который печатает
    /// конфигурацию с уже замаскированными секретами. Токены и Client Secret
    /// не попадают даже в stdout приложения; из вывода читаются только
    /// имена секций и поле `type`.
    func listRemotes() async throws -> [RemoteConnection] {
        let listing = try await execute(["listremotes"], timeout: 20)
        let names = listing.stdoutText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasSuffix(":") }
            .map { String($0.dropLast()) }
            .filter { !$0.isEmpty }

        guard !names.isEmpty else { return [] }

        let redacted = try await execute(["config", "redacted"], timeout: 20)
        let types = Self.parseRemoteTypes(fromRedactedConfig: redacted.stdoutText)

        let remotes = names.compactMap { name -> RemoteConnection? in
            guard let type = types[name]?.lowercased(), type == "yandex" else {
                return nil
            }
            return RemoteConnection(name: name, type: type)
        }

        return remotes.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Разбирает только секции и ключ `type` из вывода `rclone config redacted`.
    /// Остальные значения, включая замаскированные секреты, игнорируются.
    static func parseRemoteTypes(fromRedactedConfig text: String) -> [String: String] {
        var types: [String: String] = [:]
        var currentRemote: String?

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }

            if line.hasPrefix("["), line.hasSuffix("]"), line.count > 2 {
                currentRemote = String(line.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
                continue
            }

            guard let currentRemote,
                  let separator = line.firstIndex(of: "=") else { continue }

            let key = line[..<separator]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            guard key == "type" else { continue }

            let value = line[line.index(after: separator)...]
                .trimmingCharacters(in: .whitespaces)
            if !value.isEmpty {
                types[currentRemote] = value
            }
        }

        return types
    }

    /// Лёгкая операция для принудительного обновления OAuth-токена:
    /// rclone выполняет refresh при истёкшем access перед запросом `about`
    /// и перезаписывает токен во временном конфиге.
    func probeOAuth(remote: RemoteConnection) async throws {
        _ = try await execute(["about", remote.rcloneName], timeout: 30, tokenSyncInterval: nil)
    }

    /// Проверяет доступность remote и валидность сохранённой авторизации.
    func checkConnection(remote: RemoteConnection) async throws {
        _ = try await execute(["lsd", remote.rcloneName, "--max-depth", "1"], timeout: 30)
    }

    /// Содержимое только одной папки. Рекурсивный обход не выполняется.
    func listDirectory(remote: RemoteConnection, path: String) async throws -> [RemoteFile] {
        let target = Self.rclonePath(remoteName: remote.name, path: path)
        let result = try await execute(["lsjson", target, "--max-depth", "1"], timeout: 60)

        do {
            let files = try JSONDecoder().decode([RemoteFile].self, from: result.stdout)
            return files.sorted { lhs, rhs in
                if lhs.isDir != rhs.isDir {
                    return lhs.isDir
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        } catch {
            throw RcloneError.invalidOutput(L10n.t("rclone folder response does not match the expected format."))
        }
    }

    struct StatMetadata: Sendable, Equatable {
        let size: Int64?
        let modified: Date?
        let mimeType: String?
        let id: String?
        let hashes: [String: String]
        let isDir: Bool

        var versionIdentifier: String {
            var parts: [String] = []
            if !hashes.isEmpty {
                let sortedHashes = hashes.keys.sorted().compactMap { key in
                    hashes[key].map { "\(key)=\($0)" }
                }
                parts.append(contentsOf: sortedHashes)
            }
            if let id, !id.isEmpty {
                parts.append("id=\(id)")
            }
            if let modified {
                parts.append("m=\(Int64(modified.timeIntervalSince1970 * 1000))")
            }
            if let size {
                parts.append("s=\(size)")
            }
            return parts.isEmpty ? "unknown" : parts.joined(separator: ";")
        }
    }

    private struct RawStatEntry: Decodable {
        let size: Int64?
        let mimeType: String?
        let modTime: String?
        let isDir: Bool?
        let id: String?
        let hashes: [String: String]?

        private enum CodingKeys: String, CodingKey {
            case size = "Size"
            case mimeType = "MimeType"
            case modTime = "ModTime"
            case isDir = "IsDir"
            case id = "ID"
            case hashes = "Hashes"
        }
    }

    /// Reads metadata for a single remote file using `rclone lsjson --stat --hash`.
    func statFile(remote: RemoteConnection, path: String) async throws -> StatMetadata {
        let target = Self.rclonePath(remoteName: remote.name, path: path)
        let result = try await execute(["lsjson", "--stat", "--hash", target], timeout: 25)
        let decoder = JSONDecoder()

        let entry: RawStatEntry
        if let single = try? decoder.decode(RawStatEntry.self, from: result.stdout) {
            entry = single
        } else if let list = try? decoder.decode([RawStatEntry].self, from: result.stdout),
                  let first = list.first {
            entry = first
        } else {
            throw RcloneError.invalidOutput(L10n.t("rclone folder response does not match the expected format."))
        }

        let modified = entry.modTime.flatMap(Self.parseISODate)
        return StatMetadata(
            size: entry.size,
            modified: modified,
            mimeType: entry.mimeType,
            id: entry.id,
            hashes: entry.hashes ?? [:],
            isDir: entry.isDir ?? false
        )
    }

    /// Reads an exact byte slice via `rclone cat --offset <offset> --count <length>`.
    /// Enforces `maxBytes` strictly via ProcessRunner outputLimit.
    func readRange(
        remote: RemoteConnection,
        path: String,
        offset: Int64,
        length: Int,
        maxBytes: Int
    ) async throws -> Data {
        guard offset >= 0, length > 0, length <= maxBytes else {
            throw RcloneError.invalidOutput("Invalid read range.")
        }
        let target = Self.rclonePath(remoteName: remote.name, path: path)
        let result: ProcessResult
        do {
            result = try await executeProcess(
                arguments: [
                    "cat",
                    target,
                    "--offset", String(offset),
                    "--count", String(length)
                ],
                timeout: 45,
                outputLimit: maxBytes + 16_384
            )
        } catch let error as ProcessRunnerError {
            if case .outputLimitExceeded(let limit) = error {
                throw RcloneError.commandFailed(message: "Read exceeded \(limit) bytes", exitCode: -1)
            }
            throw RcloneError.launchFailed(error.localizedDescription)
        }

        if result.timedOut {
            throw RcloneError.timedOut(seconds: 45)
        }
        if result.exitCode != 0 {
            let message = Self.sanitizedErrorMessage(result.stderrText)
            throw RcloneError.commandFailed(message: message, exitCode: result.exitCode)
        }
        guard result.stdout.count <= maxBytes else {
            throw RcloneError.commandFailed(message: "Range read exceeded \(maxBytes) bytes", exitCode: -1)
        }
        return result.stdout
    }

    /// Reads a full remote file via `rclone cat` enforcing `maxBytes` as a hard output cap.
    func readFull(
        remote: RemoteConnection,
        path: String,
        maxBytes: Int
    ) async throws -> Data {
        let target = Self.rclonePath(remoteName: remote.name, path: path)
        let result: ProcessResult
        do {
            result = try await executeProcess(
                arguments: ["cat", target],
                timeout: 120,
                outputLimit: maxBytes + 16_384
            )
        } catch let error as ProcessRunnerError {
            if case .outputLimitExceeded(let limit) = error {
                throw RcloneError.commandFailed(message: "Read exceeded \(limit) bytes", exitCode: -1)
            }
            throw RcloneError.launchFailed(error.localizedDescription)
        }

        if result.timedOut {
            throw RcloneError.timedOut(seconds: 120)
        }
        if result.exitCode != 0 {
            let message = Self.sanitizedErrorMessage(result.stderrText)
            throw RcloneError.commandFailed(message: message, exitCode: result.exitCode)
        }
        guard result.stdout.count <= maxBytes else {
            throw RcloneError.commandFailed(message: "Read exceeded \(maxBytes) bytes", exitCode: -1)
        }
        return result.stdout
    }

    private static func parseISODate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    /// Собирает аргумент вида `YD:` или `YD:Папка/Подпапка` без shell-экранирования.
    static func rclonePath(remoteName: String, path: String) -> String {
        let name = remoteName.hasSuffix(":") ? String(remoteName.dropLast()) : remoteName
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? "\(name):" : "\(name):\(trimmed)"
    }

    /// Склеивает полный путь внутри remote из текущей папки и имени/относительного пути.
    static func joinedRemotePath(parent: String, child: String) -> String {
        let base = parent.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let name = child.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        if base.isEmpty { return name }
        if name.isEmpty { return base }
        return "\(base)/\(name)"
    }

    // MARK: - Execution

    /// Запускает rclone. Для аккаунтов приложения создаёт одноразовый
    /// защищённый конфиг, добавляет `--config` и удаляет файл после процесса.
    func executeProcess(
        arguments: [String],
        timeout: TimeInterval,
        environment: [String: String]? = nil,
        tokenSyncInterval: TimeInterval? = 15,
        standardOutput: FileHandle? = nil,
        outputLimit: Int? = nil,
        onOutput: ProcessOutputHandler? = nil
    ) async throws -> ProcessResult {
        @Sendable func run(configURL: URL?) async throws -> ProcessResult {
            let configuredArguments = configURL.map { arguments + ["--config", $0.path] } ?? arguments
            return try await runner.run(
                executableURL: executableURL,
                arguments: configuredArguments,
                timeout: timeout,
                environment: environment,
                standardOutput: standardOutput,
                outputLimit: outputLimit,
                onOutput: onOutput
            )
        }

        switch configMode {
        case .standard:
            return try await run(configURL: nil)
        case .temporary(let remoteName, let token):
            return try await SecureRcloneConfig.withConfig(
                remoteName: remoteName,
                userToken: token
            ) { configURL in
                try await run(configURL: configURL)
            }
        case .remote(let config, let tokenSynchronizer):
            return try await SecureRcloneConfig.withRemoteConfig(
                config,
                tokenSynchronizer: tokenSynchronizer,
                tokenSyncInterval: tokenSyncInterval
            ) { configURL in
                try await run(configURL: configURL)
            }
        }
    }

    private func execute(
        _ arguments: [String],
        timeout: TimeInterval,
        tokenSyncInterval: TimeInterval? = 15
    ) async throws -> ProcessResult {
        let result: ProcessResult
        do {
            result = try await executeProcess(
                arguments: arguments,
                timeout: timeout,
                tokenSyncInterval: tokenSyncInterval
            )
        } catch let error as ProcessRunnerError {
            throw RcloneError.launchFailed(error.localizedDescription)
        }

        if result.timedOut {
            throw RcloneError.timedOut(seconds: Int(timeout))
        }

        if result.exitCode != 0 {
            let message = Self.sanitizedErrorMessage(result.stderrText)
            throw RcloneError.commandFailed(message: message, exitCode: result.exitCode)
        }

        return result
    }

    /// Убирает служебные префиксы логов, маскирует возможные секреты и ограничивает длину.
    static func sanitizedErrorMessage(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        // Убираем служебные префиксы rclone, чтобы сообщение было понятно в интерфейсе.
        text = text.replacingOccurrences(
            of: "(?m)^\\d{4}/\\d{2}/\\d{2} \\d{2}:\\d{2}:\\d{2} (?:ERROR|NOTICE|INFO|DEBUG|WARNING)\\s*:\\s*",
            with: "",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: "(?m)^(?:ERROR|NOTICE|INFO|DEBUG|WARNING)\\s*:\\s*",
            with: "",
            options: .regularExpression
        )

        if let lastError = text.range(of: "last error was: ", options: [.caseInsensitive, .backwards]) {
            text = String(text[lastError.upperBound...])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        let redactionRules: [(pattern: String, template: String)] = [
            ("(?i)(token|access_token|refresh_token)\\s*[:=]\\s*\\S+", "$1: ***"),
            ("(?i)(client_secret|password|secret)\\s*[:=]\\s*\\S+", "$1: ***"),
            ("(?i)Bearer\\s+[A-Za-z0-9._~+/-]+=*", "Bearer ***")
        ]

        for rule in redactionRules {
            text = text.replacingOccurrences(
                of: rule.pattern,
                with: rule.template,
                options: .regularExpression
            )
        }

        if text.count > 1500 {
            text = String(text.prefix(1500)) + "…"
        }
        return text
    }
}

