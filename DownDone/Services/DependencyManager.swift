import CryptoKit
import Foundation

/// Снимок состояния компонента для интерфейса и диагностики.
struct ComponentStatus: Sendable, Equatable {
    let id: DependencyComponentID
    let displayName: String
    /// Извлечённая семантическая версия ("1.76.0") либо nil.
    let version: String?
    /// Путь используемого исполняемого файла.
    let path: String?
    /// Архитектуры файла ("arm64", либо несколько для universal).
    let architecture: String?
    /// Источник: bundled / user / system. nil — компонент не найден.
    let source: DependencyComponentSource?
    let isAvailable: Bool
    let state: DependencyValidationState
    /// Целостность встроенного или обновлённого бинарника подтверждена SHA-256.
    let integrityVerified: Bool
    /// Краткое пояснение состояния для пользователя.
    let message: String?

    static func unavailable(
        id: DependencyComponentID,
        displayName: String,
        message: String
    ) -> ComponentStatus {
        ComponentStatus(
            id: id,
            displayName: displayName,
            version: nil,
            path: nil,
            architecture: nil,
            source: nil,
            isAvailable: false,
            state: .failed(message),
            integrityVerified: false,
            message: message
        )
    }
}

/// Синхронная обёртка над NSLock, безопасная для вызова из async-кода:
/// методы обёртки синхронны, лок захватывается только внутри них.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

/// Универсальный менеджер исполняемых компонентов (rclone, aria2c и будущие
/// зависимости). Проверяет наличие, исполняемость, архитектуру, целостность
/// встроенных бинарников и версию. Не использует shell: процессы запускаются
/// только через `ProcessRunner` с массивом аргументов, поиск файлов — через
/// FileManager.
///
/// Приоритет источников: пользовательский (осознанный выбор владельца,
/// помечается предупреждением о доверии) → проверенное обновление yt-dlp →
/// встроенный (проверяется по зафиксированному SHA-256) → системный. Встроенный бинарник обязан
/// совпадать с SHA-256; изменённый файл не запускается как встроенный.
final class DependencyManager: @unchecked Sendable {
    static let shared = DependencyManager(ytdlpUpdates: .shared)

    private struct State {
        var descriptors: [DependencyComponentID: DependencyDescriptor] = [:]
        var statuses: [DependencyComponentID: ComponentStatus] = [:]
        var resolvedURLs: [DependencyComponentID: URL] = [:]
        /// Идентификаторы с завершённой (успешной или нет) валидацией.
        var validationOutcomes: Set<DependencyComponentID> = []
        var isValidating: Set<DependencyComponentID> = []
    }

    private let state = Locked<State>(State())
    private let locator: any DependencyLocating
    private let runner: any ProcessRunning
    private let bundleURLProvider: @Sendable () -> URL?
    private let defaults: UserDefaults?
    private let ytdlpUpdates: YTDLPUpdateStore?

    init(
        descriptors: [DependencyDescriptor] = DependencyCatalog.bundled,
        locator: any DependencyLocating = MacOSDependencyLocator(),
        runner: any ProcessRunning = ProcessRunner.shared,
        bundleURLProvider: @escaping @Sendable () -> URL? = {
            Bundle.main.bundleURL
        },
        defaults: UserDefaults? = .standard,
        ytdlpUpdates: YTDLPUpdateStore? = nil
    ) {
        var map: [DependencyComponentID: DependencyDescriptor] = [:]
        for descriptor in descriptors {
            map[descriptor.id] = descriptor
        }
        self.state.withLock { $0.descriptors = map }
        self.locator = locator
        self.runner = runner
        self.bundleURLProvider = bundleURLProvider
        self.defaults = defaults
        self.ytdlpUpdates = ytdlpUpdates
    }

    // MARK: - Registry

    /// Регистрирует дополнительный компонент (yt-dlp, ffmpeg, torrent engine).
    func register(_ descriptor: DependencyDescriptor) {
        state.withLock { $0.descriptors[descriptor.id] = descriptor }
    }

    func componentIDs() -> [DependencyComponentID] {
        state.withLock { state in
            let known = DependencyCatalog.bundled.map(\.id).filter { state.descriptors[$0] != nil }
            let extra = state.descriptors.keys
                .filter { id in !DependencyCatalog.bundled.contains(where: { $0.id == id }) }
                .sorted { $0.rawValue < $1.rawValue }
            return known + extra
        }
    }

    func descriptor(for id: DependencyComponentID) -> DependencyDescriptor? {
        state.withLock { $0.descriptors[id] }
    }

    // MARK: - Status access

    func status(for id: DependencyComponentID) -> ComponentStatus {
        state.withLock { state in
            if let status = state.statuses[id] {
                return status
            }
            guard let descriptor = state.descriptors[id] else {
                return .unavailable(
                    id: id,
                    displayName: id.rawValue,
                    message: L10n.t("Component is not registered.")
                )
            }
            return .unavailable(
                id: id,
                displayName: descriptor.displayName,
                message: L10n.t("Component has not been verified yet.")
            )
        }
    }

    var allStatuses: [ComponentStatus] {
        componentIDs().map { status(for: $0) }
    }

    // MARK: - Path resolution

    /// Встроенный бинарник внутри .app (Contents/Helpers/<name>).
    func bundledURL(for id: DependencyComponentID) -> URL? {
        guard let descriptor = descriptor(for: id),
              let bundleURL = bundleURLProvider() else {
            return nil
        }
        return bundleURL.appendingPathComponent(descriptor.bundledRelativePath)
    }

    /// Пользовательский путь из UserDefaults (исторические ключи совместимы:
    /// rcloneCustomPath / aria2CustomPath).
    func userPath(for id: DependencyComponentID) -> URL? {
        guard let descriptor = descriptor(for: id), let defaults else { return nil }
        guard let path = defaults.string(forKey: descriptor.userPathDefaultsKey),
              !path.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    /// Явный выбор пользовательского компонента. `nil` сбрасывает выбор
    /// к встроенному/системному источнику.
    func setUserPath(_ url: URL?, for id: DependencyComponentID) {
        guard let descriptor = descriptor(for: id), let defaults else { return }
        if let url {
            defaults.set(url.path, forKey: descriptor.userPathDefaultsKey)
        } else {
            defaults.removeObject(forKey: descriptor.userPathDefaultsKey)
        }
    }

    /// Валидированный URL последней проверки. Используется движками загрузок.
    func resolvedURL(for id: DependencyComponentID) -> URL? {
        state.withLock { $0.resolvedURLs[id] }
    }

    /// Быстрый синхронный кандидат для движков: результат последней валидации,
    /// при её отсутствии — проверка существования без запуска процессов.
    /// Если валидация завершилась ошибкой, испорченный/недоступный файл
    /// движкам не выдаётся: тяжёлые проверки не повторяются, файл не запускается.
    func syncCandidateURL(for id: DependencyComponentID) -> URL? {
        let outcomeExists = state.withLock { $0.validationOutcomes.contains(id) }
        if outcomeExists {
            return resolvedURL(for: id)
        }

        for (url, _) in lightweightCandidates(for: id) where
            FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        return nil
    }

    private func lightweightCandidates(
        for id: DependencyComponentID
    ) -> [(url: URL, source: DependencyComponentSource)] {
        guard let descriptor = descriptor(for: id) else { return [] }
        var result: [(URL, DependencyComponentSource)] = []
        // Порядок совпадает с приоритетом валидации: пользовательский →
        // встроенный → системный.
        if let user = userPath(for: id) {
            result.append((user, .user))
        }
        if id == .ytDlp, let candidate = ytdlpUpdates?.activeCandidate(newerThan: descriptor.pinnedVersion),
           DownloadedComponentStore.validFile(candidate.url, digest: candidate.digest) {
            result.append((candidate.url, .verifiedUpdate))
        }
        let downloadedEntry = DownloadedComponentStore.shared.selection(for: descriptor)
        let downloadedIsNewerThanBundled = downloadedEntry.map {
            ComponentsManifestUpdater.compareVersions($0.selection.version, descriptor.pinnedVersion) == .orderedDescending
        } ?? false
        if downloadedIsNewerThanBundled, let downloaded = downloadedEntry?.url {
            result.append((downloaded, .downloaded))
        }
        if let bundled = bundledURL(for: id) {
            result.append((bundled, .bundled))
        }
        if !downloadedIsNewerThanBundled, let downloaded = downloadedEntry?.url {
            result.append((downloaded, .downloaded))
        }
        for path in locator.systemCandidatePaths(executableName: descriptor.executableName) {
            result.append((URL(fileURLWithPath: path), .system))
        }
        return result
    }

    // MARK: - Validation

    /// Полная проверка компонента: наличие, исполняемость, архитектура,
    /// целостность SHA-256 (для встроенных) и версия. Тяжёлые операции
    /// выполняются вне главного потока.
    @discardableResult
    func validate(_ id: DependencyComponentID, waitForCurrent: Bool = false) async -> ComponentStatus {
        guard !Task.isCancelled else { return status(for: id) }
        while !state.withLock({ $0.isValidating.insert(id).inserted }) {
            guard waitForCurrent, !Task.isCancelled else { return status(for: id) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        defer {
            _ = state.withLock { $0.isValidating.remove(id) }
        }
        guard !Task.isCancelled else { return status(for: id) }

        guard let descriptor = descriptor(for: id) else {
            let missing = ComponentStatus.unavailable(
                id: id,
                displayName: id.rawValue,
                message: L10n.t("Component is not registered.")
            )
            store(missing, resolved: nil, for: id)
            return missing
        }

        guard let outcome = await validateDescriptor(descriptor) else {
            return status(for: id)
        }
        store(outcome.status, resolved: outcome.url, for: id)
        return outcome.status
    }

    /// Проверяет все зарегистрированные компоненты последовательно.
    func validateAll() async {
        for id in componentIDs() {
            guard !Task.isCancelled else { break }
            // Если другой вызов уже проверяет этот компонент, ждём его результат:
            // иначе статус остаётся «ещё не проверен» и приложение ложно считает
            // компонент отсутствующим.
            await validate(id, waitForCurrent: true)
        }
    }

    func installYTDLPUpdate(
        version: String,
        onProgress: (@Sendable (MediaComponentUpdater.ProgressStage) -> Void)? = nil
    ) async throws {
        guard let ytdlpUpdates,
              let descriptor = descriptor(for: .ytDlp),
              userPath(for: .ytDlp) == nil,
              MediaComponentUpdater.compare(version, descriptor.pinnedVersion) == .orderedDescending else {
            throw MediaComponentUpdater.UpdateError.response
        }
        try await MediaComponentUpdater(runner: runner).install(version: version, in: ytdlpUpdates, onProgress: onProgress)
        let status = await validate(.ytDlp, waitForCurrent: true)
        guard status.source == .verifiedUpdate, status.version == version else {
            throw MediaComponentUpdater.UpdateError.executable
        }
        MediaMetadataCache.shared.invalidateAll()
    }

    func useBundledYTDLP() async throws {
        try ytdlpUpdates?.useBundledVersion()
        await validate(.ytDlp, waitForCurrent: true)
        MediaMetadataCache.shared.invalidateAll()
    }

    private func store(
        _ status: ComponentStatus,
        resolved: URL?,
        for id: DependencyComponentID
    ) {
        state.withLock { state in
            state.statuses[id] = status
            state.resolvedURLs[id] = resolved
            state.validationOutcomes.insert(id)
        }
    }

    private struct ValidationOutcome {
        let status: ComponentStatus
        let url: URL?
    }

    private func validateDescriptor(_ descriptor: DependencyDescriptor) async -> ValidationOutcome? {
        guard !Task.isCancelled else { return nil }
        var notes: [String] = []
        var lastFailure: String?

        // 1. Пользовательский путь — осознанный выбор владельца: он имеет
        //    приоритет над автоматическими источниками и помечается
        //    предупреждением о доверии. «Сбросить к встроенному» убирает его.
        if let userURL = userPath(for: descriptor.id) {
            switch await validateExternal(userURL, descriptor: descriptor, source: .user) {
            case .success(let status):
                return ValidationOutcome(status: status, url: userURL)
            case .failure(let message):
                lastFailure = message
                notes.append(L10n.f("Selected custom file could not be used: %@", message))
            case .cancelled:
                return nil
            }
        }

        if descriptor.id == .ytDlp,
           let candidate = ytdlpUpdates?.activeCandidate(newerThan: descriptor.pinnedVersion) {
            let values = try? candidate.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            if let values, values.isRegularFile == true, values.isSymbolicLink == false,
               let size = values.fileSize, size > 0, size <= MediaComponentUpdater.maximumBinarySize,
               await Self.sha256Hex(ofFileAt: candidate.url) == candidate.digest {
                switch await validateExecutable(
                    candidate.url,
                    descriptor: descriptor,
                    source: .verifiedUpdate,
                    integrityVerified: true,
                    additionalWarning: nil,
                    expectedVersion: candidate.version
                ) {
                case .success(let status):
                    return ValidationOutcome(status: status, url: candidate.url)
                case .failure(let message):
                    notes.append(message)
                case .cancelled:
                    return nil
                }
            }
        }

        let downloadedEntry = DownloadedComponentStore.shared.selection(for: descriptor)
        let downloadedIsNewerThanBundled = downloadedEntry.map {
            ComponentsManifestUpdater.compareVersions($0.selection.version, descriptor.pinnedVersion) == .orderedDescending
        } ?? false

        if downloadedIsNewerThanBundled, let downloaded = downloadedEntry {
            switch await validateExecutable(downloaded.url, descriptor: descriptor, source: .downloaded, integrityVerified: true, additionalWarning: nil) {
            case .success(let status): return ValidationOutcome(status: status, url: downloaded.url)
            case .failure(let message): notes.append(message)
            case .cancelled: return nil
            }
        }

        // Встроенный компонент проверяется по SHA-256.
        if let bundledURL = bundledURL(for: descriptor.id) {
            switch await validateBundled(bundledURL, descriptor: descriptor) {
            case .success(let status):
                return ValidationOutcome(status: status, url: bundledURL)
            case .failure(let message):
                lastFailure = message
                notes.append(L10n.f("Bundled: %@", message))
            case .cancelled:
                return nil
            }
        }

        if !downloadedIsNewerThanBundled, let downloaded = downloadedEntry {
            switch await validateExecutable(downloaded.url, descriptor: descriptor, source: .downloaded, integrityVerified: true, additionalWarning: nil) {
            case .success(let status): return ValidationOutcome(status: status, url: downloaded.url)
            case .failure(let message): notes.append(message)
            case .cancelled: return nil
            }
        }

        // 3. Системные пути.
        for path in locator.systemCandidatePaths(executableName: descriptor.executableName) {
            guard !Task.isCancelled else { return nil }
            let url = URL(fileURLWithPath: path)
            switch await validateExternal(url, descriptor: descriptor, source: .system) {
            case .success(let status):
                if !notes.isEmpty {
                    let combined = "\(status.message ?? "") \(notes.joined(separator: " "))"
                    let merged = ComponentStatus(
                        id: status.id,
                        displayName: status.displayName,
                        version: status.version,
                        path: status.path,
                        architecture: status.architecture,
                        source: status.source,
                        isAvailable: status.isAvailable,
                        state: .warning(combined),
                        integrityVerified: status.integrityVerified,
                        message: combined
                    )
                    return ValidationOutcome(status: merged, url: url)
                }
                return ValidationOutcome(status: status, url: url)
            case .failure(let message):
                lastFailure = message
            case .cancelled:
                return nil
            }
        }

        guard !Task.isCancelled else { return nil }
        let message: String
        if let lastFailure {
            message = "\(descriptor.purposeDescription) \(lastFailure)"
        } else {
            message = L10n.f("%@ Component not found.", descriptor.purposeDescription)
        }

        return ValidationOutcome(
            status: ComponentStatus.unavailable(
                id: descriptor.id,
                displayName: descriptor.displayName,
                message: message
            ),
            url: nil
        )
    }

    private enum ValidationStep {
        case success(ComponentStatus)
        case failure(String)
        case cancelled
    }

    private func validateBundled(
        _ url: URL,
        descriptor: DependencyDescriptor
    ) async -> ValidationStep {
        guard !Task.isCancelled else { return .cancelled }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .failure(L10n.t("Bundled file is missing."))
        }
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            return .failure(L10n.t("Bundled file is not executable."))
        }

        let actualHash = await Self.sha256Hex(ofFileAt: url)
        guard !Task.isCancelled else { return .cancelled }
        guard let actualHash, actualHash == descriptor.bundledSHA256.lowercased() else {
            return .failure(
                L10n.t("Bundled file integrity check failed (SHA-256 mismatch).")
            )
        }

        // Хэш уже подтверждён, поэтому сбой запуска считаем временным
        // (первый запуск после установки, нагрузка системы, проверка Gatekeeper)
        // и повторяем проверку, прежде чем объявить встроенный файл неисправным.
        var result = await validateExecutable(
            url,
            descriptor: descriptor,
            source: .bundled,
            integrityVerified: true,
            additionalWarning: nil
        )
        for _ in 0..<2 {
            if case .cancelled = result { return .cancelled }
            guard case .failure = result, !Task.isCancelled else { break }
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return .cancelled }
            result = await validateExecutable(
                url,
                descriptor: descriptor,
                source: .bundled,
                integrityVerified: true,
                additionalWarning: nil
            )
        }
        return result
    }

    private func validateExternal(
        _ url: URL,
        descriptor: DependencyDescriptor,
        source: DependencyComponentSource
    ) async -> ValidationStep {
        guard !Task.isCancelled else { return .cancelled }
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            return .failure(L10n.t("File not found or not executable."))
        }

        var warning: String? = nil
        if source == .user {
            warning = L10n.t("Using an external executable. Make sure you trust its source.")
        }

        return await validateExecutable(
            url,
            descriptor: descriptor,
            source: source,
            integrityVerified: false,
            additionalWarning: warning
        )
    }

    private func validateExecutable(
        _ url: URL,
        descriptor: DependencyDescriptor,
        source: DependencyComponentSource,
        integrityVerified: Bool,
        additionalWarning additional: String?,
        expectedVersion: String? = nil
    ) async -> ValidationStep {
        guard !Task.isCancelled else { return .cancelled }
        let architectures = MachOArchitecture.architectures(ofFileAt: url)
        if architectures.isEmpty {
            return .failure(L10n.t("File is not a Mach-O executable."))
        }
        guard MachOArchitecture.isCompatible(withHost: architectures) else {
            return .failure(
                L10n.f("File architecture (%@) is incompatible with this Mac.", architectures.joined(separator: ", "))
            )
        }

        // Проверка версии: прямой запуск процесса, без shell.
        let result: ProcessResult
        do {
            result = try await runner.run(
                executableURL: url,
                arguments: expectedVersion == nil ? descriptor.versionArguments : ["--ignore-config", "--version"],
                timeout: 15,
                environment: descriptor.id == .aria2 ? Aria2RuntimeEnvironment.values(for: url) : nil,
                onOutput: nil
            )
        } catch {
            if error is CancellationError || Task.isCancelled {
                return .cancelled
            }
            return .failure(L10n.f("Failed to launch: %@", error.localizedDescription))
        }

        guard result.exitCode == 0, !result.timedOut else {
            return .failure(L10n.f("Failed to launch (exit code %lld).", Int64(result.exitCode)))
        }
        let firstLine = result.stdoutText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
            ?? ""

        // Файл, который выводит ожидаемую строку версии, признаётся
        // компонентом; произвольный файл с тем же именем — нет.
        let versionMatches = expectedVersion.map { firstLine == $0 }
            ?? firstLine.lowercased().contains(descriptor.versionOutputNeedle.lowercased())
        guard versionMatches else {
            return .failure(L10n.f("File does not behave like %@.", descriptor.displayName))
        }

        let parsedVersion = expectedVersion ?? Self.firstSemanticVersion(in: firstLine)
        var state = DependencyValidationState.ready
        var warningMessage: String? = nil

        if expectedVersion == nil, let parsedVersion, parsedVersion != descriptor.pinnedVersion {
            let comparison = Self.compareVersions(parsedVersion, descriptor.pinnedVersion)
            let detail: String
            switch comparison {
            case .orderedAscending:
                detail = L10n.f("Version %@ is older than bundled %@.", parsedVersion, descriptor.pinnedVersion)
            case .orderedDescending:
                detail = L10n.f("Version %@ is newer than bundled %@.", parsedVersion, descriptor.pinnedVersion)
            case .orderedSame:
                detail = ""
            }
            if !detail.isEmpty {
                state = .warning(detail)
                warningMessage = detail
            }
        }

        if let additional {
            let merged = [additional, warningMessage].compactMap { $0 }.joined(separator: " ")
            state = .warning(merged)
            warningMessage = merged
        }

        return .success(
            ComponentStatus(
                id: descriptor.id,
                displayName: descriptor.displayName,
                version: parsedVersion,
                path: url.path,
                architecture: architectures.joined(separator: ", "),
                source: source,
                isAvailable: true,
                state: state,
                integrityVerified: integrityVerified,
                message: warningMessage
            )
        )
    }

    // MARK: - Helpers

    static func sha256Hex(ofFileAt url: URL) async -> String? {
        guard let data = try? Data(contentsOf: url, options: [.alwaysMapped]) else {
            return nil
        }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func firstSemanticVersion(in text: String) -> String? {
        let pattern = #"\d+\.\d+(\.\d+)?"#
        guard let range = text.range(of: pattern, options: .regularExpression) else {
            return nil
        }
        return String(text[range])
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsParts = lhs.split(separator: ".").compactMap { Int($0) }
        let rhsParts = rhs.split(separator: ".").compactMap { Int($0) }
        let count = max(lhsParts.count, rhsParts.count)
        for index in 0..<count {
            let left = index < lhsParts.count ? lhsParts[index] : 0
            let right = index < rhsParts.count ? rhsParts[index] : 0
            if left != right {
                return left < right ? .orderedAscending : .orderedDescending
            }
        }
        return .orderedSame
    }
}
