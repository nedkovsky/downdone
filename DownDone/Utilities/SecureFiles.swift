import Darwin
import Foundation

enum SecureFilesError: LocalizedError {
    case applicationSupportUnavailable
    case cannotCreateDirectory(String)
    case cannotCreateFile(String)
    case cannotSetPermissions(String)

    var errorDescription: String? {
        switch self {
        case .applicationSupportUnavailable:
            L10n.t("Failed to locate the Application Support directory.")
        case .cannotCreateDirectory(let path):
            L10n.f("Failed to create private directory: %@", path)
        case .cannotCreateFile(let path):
            L10n.f("Failed to create private file: %@", path)
        case .cannotSetPermissions(let path):
            L10n.f("Failed to set file permissions: %@", path)
        }
    }
}

/// Работа с приватными файлами приложения: каталоги 0700, файлы 0600.
enum SecureFiles {
    static let appSupportDirectoryName = "DownDone"
    // Compatibility identifier for existing installations; keep this value unchanged.
    static let legacyAppSupportDirectoryName = "YandexDownloader"

    static func canonicalPath(_ path: String) throws -> String {
        guard let resolved = realpath(path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func applicationSupportDirectory() throws -> URL {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw SecureFilesError.applicationSupportUnavailable
        }
        migrateLegacyApplicationSupportIfNeeded(in: base)
        let directory = base.appendingPathComponent(appSupportDirectoryName, isDirectory: true)
        try ensurePrivateDirectory(directory)
        return directory
    }

    /// Safely migrates an older data directory once, without replacing existing data.
    static func migrateLegacyApplicationSupportIfNeeded(in baseDirectory: URL) {
        let fm = FileManager.default
        let legacyDir = baseDirectory.appendingPathComponent(legacyAppSupportDirectoryName, isDirectory: true)
        let newDir = baseDirectory.appendingPathComponent(appSupportDirectoryName, isDirectory: true)

        let newExists = fm.fileExists(atPath: newDir.path)
            || ((try? newDir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true)
        if newExists {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: newDir.path)
            return
        }

        guard fm.fileExists(atPath: legacyDir.path) else {
            return
        }

        let legacyValues = try? legacyDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard legacyValues?.isDirectory == true, legacyValues?.isSymbolicLink == false else {
            return
        }

        do {
            try fm.moveItem(at: legacyDir, to: newDir)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: newDir.path)
        } catch {
            // При ошибке переноса legacyDir не удаляется.
        }
    }

    static func ensurePrivateDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: url.path
            )
        } catch {
            throw SecureFilesError.cannotCreateDirectory(url.path)
        }
    }

    static func createPrivateFile(at url: URL, contents: Data) throws {
        try ensurePrivateDirectory(url.deletingLastPathComponent())

        let created = FileManager.default.createFile(
            atPath: url.path,
            contents: contents,
            attributes: [.posixPermissions: 0o600]
        )
        guard created else {
            throw SecureFilesError.cannotCreateFile(url.path)
        }

        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        } catch {
            throw SecureFilesError.cannotSetPermissions(url.path)
        }
    }

    static func writePrivateAtomic(_ data: Data, to url: URL) throws {
        try ensurePrivateDirectory(url.deletingLastPathComponent())
        do {
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        } catch {
            throw SecureFilesError.cannotCreateFile(url.path)
        }
    }

    /// Помечает служебный файл скрытым в Finder (BSD-флаг `UF_HIDDEN`),
    /// не меняя его имя и не мешая докачке или удалению.
    static func hideFromFinderIfPresent(_ url: URL) {
        var mutableURL = url
        guard FileManager.default.fileExists(atPath: mutableURL.path) else { return }
        if (try? mutableURL.resourceValues(forKeys: [.isHiddenKey]).isHidden) == true {
            return
        }
        var values = URLResourceValues()
        values.isHidden = true
        try? mutableURL.setResourceValues(values)
    }
}
