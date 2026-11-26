import Foundation

enum CloudOAuthError: LocalizedError, Equatable {
    case rcloneUnavailable
    case invalidConfiguration
    case cancelled
    case timedOut
    case accessDenied(String?)
    case rateLimited
    case tokenRefreshFailed
    case protocolError(String)
    case noTokenReceived

    var errorDescription: String? {
        switch self {
        case .rcloneUnavailable:
            return L10n.t("Built-in rclone was not found. Check components in Settings.")
        case .invalidConfiguration:
            return L10n.t("Could not prepare authorization parameters for this provider.")
        case .cancelled:
            return L10n.t("Authorization cancelled.")
        case .timedOut:
            return L10n.t("Authorization timed out. Click Connect and try again.")
        case .accessDenied(let details):
            if let details, !details.isEmpty {
                return L10n.f("Access denied: %@", details)
            }
            return L10n.t("Access denied. Connection was not completed.")
        case .rateLimited:
            return L10n.t("Provider API rate limit exceeded. Please wait a moment and try again.")
        case .tokenRefreshFailed:
            return L10n.t("Could not refresh token. Please reconnect the account.")
        case .protocolError(let details):
            let sanitized = details.isEmpty ? L10n.t("provider returned an error") : details
            return L10n.f("Authorization failed: %@", sanitized)
        case .noTokenReceived:
            return L10n.t("No token received. Please try again.")
        }
    }

    /// Переводит вывод rclone в понятное сообщение.
    /// Токены и секреты из вывода не попадают в сообщение.
    static func fromProcessOutput(
        stdout: String,
        stderr: String,
        timedOut: Bool
    ) -> CloudOAuthError {
        if timedOut { return .timedOut }

        let combined = (stdout + "\n" + stderr).lowercased()

        if combined.contains("access_denied")
            || combined.contains("access denied")
            || combined.contains("permission denied") {
            return .accessDenied(nil)
        }
        if combined.contains("user cancelled") || combined.contains("user canceled") {
            return .cancelled
        }
        if combined.contains("invalid_grant") {
            return .tokenRefreshFailed
        }
        if combined.contains("rate limit") || combined.contains("ratelimit")
            || combined.contains("too many requests") || combined.contains("429") {
            return .rateLimited
        }
        if combined.contains("timed out") || combined.contains("timeout") {
            return .timedOut
        }

        let detail: String?
        if let range = combined.range(of: "error: (.*)", options: .regularExpression) {
            let matched = String(combined[range]).replacingOccurrences(of: "^error: ", with: "", options: .regularExpression)
            detail = Self.redacted(matched)
        } else {
            detail = nil
        }
        return .protocolError(detail ?? "")
    }

    /// Маскирует секреты в тексте перед показом пользователю.
    static func redacted(_ text: String) -> String {
        var sanitized = text
        let rules: [(pattern: String, template: String)] = [
            ("(?i)\"(access_token|refresh_token|client_secret)\"\\s*:\\s*\"[^\"]*\"", "\"$1\":\"***\""),
            ("(?i)(token|secret)=\\S+", "$1=***")
        ]
        for rule in rules {
            sanitized = sanitized.replacingOccurrences(
                of: rule.pattern,
                with: rule.template,
                options: .regularExpression
            )
        }
        if sanitized.count > 300 {
            sanitized = String(sanitized.prefix(300)) + "…"
        }
        return sanitized
    }
}

/// Авторизация облачных провайдеров через встроенный rclone.
///
/// Механика: `rclone authorize <backend> <base64-опции>` запускает авторизацию:
/// - rclone сам открывает системный браузер (или печатает ссылку);
/// - принимает callback на loopback 127.0.0.1:53682 с проверкой state;
/// - PKCE и прочие требования протокола обрабатывает rclone;
/// - печатает JSON-токен между маркерами `--->` и `<---End paste`.
///
/// DownDone читает токен, сохраняет его в Keychain (через AccountManager)
/// и не передаёт его в UI, логи, историю или изолированный браузер загрузок.
@MainActor
final class CloudOAuthService: ObservableObject {
    enum Phase: Equatable {
        case idle
        case authorizing
        /// Токен получен, идёт проверка подключения.
        case validating
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var statusText: String?
    /// Токен для AccountManager; в UI не отображается и не логируется.
    private(set) var obtainedTokenJSON: String?

    private var authorizeTask: Task<Void, Never>?

    /// Лог NOTICE-строк rclone без секретов.
    private var log = ""

    func cancel() {
        authorizeTask?.cancel()
        authorizeTask = nil
        phase = .failed(CloudOAuthError.cancelled.errorDescription ?? L10n.t("Authorization cancelled."))
    }

    func reset() {
        authorizeTask?.cancel()
        authorizeTask = nil
        phase = .idle
        statusText = nil
        obtainedTokenJSON = nil
        log = ""
    }

    /// Запускает `rclone authorize` для провайдера.
    /// - Parameters:
    ///   - profile: OAuth-профиль провайдера.
    ///   - executableURL: встроенный rclone из DependencyManager.
    ///   - clientID/clientSecret: только для провайдеров с собственным
    ///     OAuth-клиентом (Google Drive).
    ///   - driveType: OneDrive — personal/business.
    ///   - completion: JSON-токен или ошибка. Токен предназначен
    ///     исключительно для Keychain.
    func authorize(
        profile: CloudProviderProfile,
        executableURL: URL,
        clientID: String? = nil,
        clientSecret: String? = nil,
        driveType: String? = nil,
        completion: @escaping @MainActor (Result<String, CloudOAuthError>) -> Void
    ) {
        reset()
        phase = .authorizing
        statusText = L10n.f("Opening browser to authorize %@…", profile.displayName)

        let blob: String
        do {
            blob = try profile.authorizeBlob(
                clientID: clientID,
                clientSecret: clientSecret,
                driveType: driveType
            )
        } catch {
            let oauthError = error as? CloudOAuthError ?? .invalidConfiguration
            phase = .failed(oauthError.errorDescription ?? L10n.t("Could not start authorization."))
            completion(.failure(oauthError))
            return
        }

        authorizeTask = Task {
            let buffer = OutputBuffer()

            do {
                let result = try await ProcessRunner.shared.run(
                    executableURL: executableURL,
                    arguments: ["authorize", profile.backendType, blob],
                    timeout: 10 * 60,
                    environment: nil,
                    onOutput: { stream, chunk in
                        let text = String(decoding: chunk, as: UTF8.self)
                        buffer.append(text, to: stream)

                        let notice = text
                            .split(whereSeparator: \.isNewline)
                            .last { line in
                                line.contains("NOTICE") || line.contains("Error")
                            }
                            .map { String($0.trimmingCharacters(in: .whitespaces)) }
                        if let notice {
                            Task { @MainActor in
                                self.statusText = Self.friendlyNotice(notice)
                            }
                        }
                    }
                )

                if Task.isCancelled {
                    throw CancellationError()
                }

                let (stdout, stderr) = buffer.values

                guard result.exitCode == 0 else {
                    throw CloudOAuthError.fromProcessOutput(
                        stdout: stdout,
                        stderr: stderr,
                        timedOut: result.timedOut
                    )
                }

                guard let token = Self.parseToken(fromOutput: stdout) else {
                    throw CloudOAuthError.noTokenReceived
                }

                self.statusText = L10n.f("%@ authorization complete. Verifying connection…", profile.displayName)
                self.obtainedTokenJSON = token
                self.phase = .validating
                completion(.success(token))
            } catch is CancellationError {
                self.phase = .failed(CloudOAuthError.cancelled.errorDescription ?? "")
                completion(.failure(.cancelled))
                return
            } catch let error as CloudOAuthError {
                self.phase = .failed(error.errorDescription ?? L10n.t("Authorization was not completed."))
                completion(.failure(error))
                return
            } catch {
                let (stdout, stderr) = buffer.values
                let oauthError = CloudOAuthError.fromProcessOutput(
                    stdout: stdout,
                    stderr: stderr,
                    timedOut: false
                )
                self.phase = .failed(oauthError.errorDescription ?? L10n.t("Authorization was not completed."))
                completion(.failure(oauthError))
                return
            }
        }
    }

    /// Потокобезопасный сбор вывода rclone authorize (Swift 6: захват
    /// изменяемых переменных в @Sendable-замыкании запрещён).
    private final class OutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var stdoutText = ""
        private var stderrText = ""

        func append(_ text: String, to stream: ProcessStream) {
            lock.lock()
            defer { lock.unlock() }
            if stream == .stdout {
                stdoutText += text
            } else {
                stderrText += text
            }
        }

        var values: (stdout: String, stderr: String) {
            lock.lock()
            defer { lock.unlock() }
            return (stdoutText, stderrText)
        }
    }

    /// Извлекает токен из вывода `rclone authorize`
    /// (строка между `--->` и `<---End paste`).
    ///
    /// Два формата вывода:
    /// 1. Без blob (`rclone authorize backend`): чистый JSON-токен.
    /// 2. С blob (`rclone authorize backend base64blob`): base64url-encoded
    ///    config map — JSON с ключом "token". DownDone декодирует и
    ///    извлекает токен.
    static func parseToken(fromOutput output: String) -> String? {
        // Последний маркер начала (в случае if later outputs include "--->" earlier for other messages)
        guard let startRange = output.range(of: "--->", options: .backwards) else { return nil }
        guard let endRange = output.range(of: "<---End paste", range: startRange.upperBound..<output.endIndex) else {
            return nil
        }
        let candidate = String(output[startRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Формат 1: чистый JSON с access_token
        if let tokenJSON = validateTokenJSON(candidate) {
            return tokenJSON
        }

        // Формат 2: base64url-encoded config map → декодировать → token
        if let decodedConfig = decodeBase64ConfigMap(candidate) {
            if let tokenString = decodedConfig["token"] as? String {
                return validateTokenJSON(tokenString)
            }
        }

        return nil
    }

    /// Проверяет, является ли строка валидным JSON-токеном с access_token.
    private static func validateTokenJSON(_ candidate: String) -> String? {
        guard candidate.hasPrefix("{"),
              candidate.hasSuffix("}"),
              let data = candidate.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = object["access_token"] as? String, !accessToken.isEmpty else {
            return nil
        }
        return candidate
    }

    /// Декодирует base64url-encoded config map (формат rclone authorize с blob).
    /// Возвращает словарь, из которого извлекается ключ "token".
    private static func decodeBase64ConfigMap(_ candidate: String) -> [String: Any]? {
        // base64 с URL-safe алфавитом (rclone использует base64.URLEncoding)
        var base64 = candidate
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        // Дополняем до кратности 4
        while base64.count % 4 != 0 {
            base64 += "="
        }
        guard let decodedData = Data(base64Encoded: base64),
              let object = try? JSONSerialization.jsonObject(with: decodedData) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func friendlyNotice(_ notice: String) -> String {
        if notice.contains("Waiting for code") {
            return L10n.t("Waiting for access confirmation in browser…")
        }
        if notice.contains("Log in") || notice.contains("authorize") {
            return L10n.t("Confirm access on the provider's page.")
        }
        if notice.contains("Please go to the following link") {
            return L10n.t("Open the link from your browser if the window did not open.")
        }
        return CloudOAuthError.redacted(notice)
    }
}
