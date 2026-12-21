import Foundation

/// aria2 loads the OpenSSL legacy provider unconditionally for BitTorrent RC4.
/// The provider module travels with the app; point aria2 at it when present.
enum Aria2RuntimeEnvironment {
    static func values(for executableURL: URL) -> [String: String] {
        let standardized = executableURL.standardizedFileURL
        let helpersDir = standardized.deletingLastPathComponent()
        guard helpersDir.lastPathComponent == "Helpers" else { return [:] }
        let contentsDir = helpersDir.deletingLastPathComponent()
        guard contentsDir.lastPathComponent == "Contents" else { return [:] }
        let modules = contentsDir
            .appendingPathComponent("Frameworks/ossl-modules", isDirectory: true)
        guard FileManager.default.fileExists(
            atPath: modules.appendingPathComponent("legacy.dylib").path
        ) else { return [:] }
        return ["OPENSSL_MODULES": modules.path]
    }

    static func merging(_ base: [String: String], for executableURL: URL) -> [String: String] {
        values(for: executableURL).merging(base) { current, _ in current }
    }
}

enum Aria2LocatorError: LocalizedError, Equatable {
    case notFound
    case invalidExecutable(String)
    case versionFailed(String)

    var errorDescription: String? {
        switch self {
        case .notFound:
            L10n.t("aria2 not found. The app uses the bundled aria2c; choose another file in Settings only if necessary.")
        case .invalidExecutable(let path):
            L10n.f("File \"%@\" is not an executable aria2c.", path)
        case .versionFailed(let details):
            L10n.f("Failed to start aria2. %@", details)
        }
    }
}

/// Точка доступа к aria2c через DependencyManager.
/// Поиск сначала учитывает встроенный бинарник из поставки приложения
/// (Contents/Helpers/aria2c), затем пользовательский и системный путь.
/// Список системных путей определён в MacOSDependencyLocator.
enum Aria2Locator {
    static var knownPaths: [String] {
        MacOSDependencyLocator().systemCandidatePaths(executableName: "aria2c")
    }

    static let customPathDefaultsKey = "aria2CustomPath"

    /// Кандидаты для ручного выбора при отсутствии встроенного компонента.
    static func candidates(customPath: String?) -> [String] {
        var paths: [String] = []
        if let customPath, !customPath.isEmpty {
            paths.append(customPath)
        }
        paths.append(contentsOf: knownPaths)

        var seen = Set<String>()
        return paths.filter { path in
            guard FileManager.default.isExecutableFile(atPath: path) else { return false }
            return seen.insert(path).inserted
        }
    }

    /// URL для движка загрузок: результат последней валидации DependencyManager,
    /// при её отсутствии — быстрое наличие/исполняемость без запуска процессов.
    static func currentExecutableURL() -> URL? {
        DependencyManager.shared.syncCandidateURL(for: .aria2)
    }

    static func version(at url: URL) async throws -> String {
        let result: ProcessResult
        do {
            result = try await ProcessRunner.shared.run(
                executableURL: url,
                arguments: ["--version"],
                timeout: 10,
                environment: Aria2RuntimeEnvironment.values(for: url)
            )
        } catch {
            throw Aria2LocatorError.versionFailed(error.localizedDescription)
        }

        guard result.exitCode == 0 else {
            throw Aria2LocatorError.versionFailed(L10n.f("exit code %lld", Int64(result.exitCode)))
        }
        let firstLine = result.stdoutText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let firstLine, firstLine.lowercased().contains("aria2") else {
            throw Aria2LocatorError.invalidExecutable(url.path)
        }
        return firstLine
    }

    static var knownPathsForDisplay: String {
        knownPaths.joined(separator: "\n")
    }
}
