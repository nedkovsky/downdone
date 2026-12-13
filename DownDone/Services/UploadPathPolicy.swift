import Foundation

enum UploadPathError: LocalizedError, Equatable {
    case invalidRemoteName
    case invalidRemotePath
    case invalidItemName
    case missingLocalSource
    case localSourceChanged
    case symbolicLink
    case destinationOutsideStorage

    var errorDescription: String? {
        switch self {
        case .invalidRemoteName:
            L10n.t("Invalid remote name for upload.")
        case .invalidRemotePath:
            L10n.t("Invalid upload destination path.")
        case .invalidItemName:
            L10n.t("Invalid file or folder name for upload.")
        case .missingLocalSource:
            L10n.t("The selected local file or folder is unavailable.")
        case .localSourceChanged:
            L10n.t("The selected local file or folder changed and can no longer be uploaded.")
        case .symbolicLink:
            L10n.t("Symbolic links cannot be uploaded.")
        case .destinationOutsideStorage:
            L10n.t("The destination folder is outside the connected storage.")
        }
    }
}

/// Whether the saved authorization for an account can write to the cloud.
/// This is derived from the options stored when the account was connected,
/// not from current code defaults: an old read-only token is never silently
/// treated as upgraded just because new connections request write scopes.
enum CloudUploadAuthorizationState: String, Equatable, Sendable {
    case available
    case requiresReconnect
    case unknown
    case unsupported

    var permitsUploadAttempt: Bool {
        self == .available || self == .unknown
    }
}

enum CloudUploadCapability {
    static func state(
        providerID: ProviderID,
        options: [String: String]
    ) -> CloudUploadAuthorizationState {
        switch providerID {
        case .googleDrive:
            let raw = (options["scope"] ?? "")
                .lowercased()
            guard !raw.isEmpty else { return .unknown }
            let scopes = raw
                .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" })
                .map(String.init)
            if scopes.contains(where: { $0 == "drive" || $0 == "drive.file" }) {
                return .available
            }
            if scopes.contains(where: { $0.hasPrefix("drive.") }) {
                return .requiresReconnect
            }
            return .unknown
        case .oneDrive:
            let raw = (options["access_scopes"] ?? "").lowercased()
            guard !raw.isEmpty else { return .unknown }
            if raw.contains("files.readwrite") {
                return .available
            }
            if raw.contains("files.read") {
                return .requiresReconnect
            }
            return .unknown
        case .dropbox, .yandexDisk, .iCloudDrive:
            return .available
        default:
            return .unsupported
        }
    }
}

/// Validates upload sources and remote destinations before anything is
/// enqueued. rclone arguments are always passed as an array; these checks
/// additionally reject traversal, control characters, and malformed names.
enum UploadPathPolicy {
    static func validateRemoteName(_ remoteName: String) throws -> String {
        let value = remoteName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        guard !value.contains(":"),
              !value.contains("/"),
              !value.contains("\\"),
              !value.contains("["),
              !value.contains("]"),
              !value.contains("\n"),
              !value.contains("\r"),
              !value.contains("\0") else {
            throw UploadPathError.invalidRemoteName
        }
        return value
    }

    static func validateRemotePath(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.contains("\0"),
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              !trimmed.contains("\\") else {
            throw UploadPathError.invalidRemotePath
        }
        guard !trimmed.isEmpty else { return "" }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        for component in components {
            _ = try validateItemName(String(component))
        }
        return trimmed
    }

    static func validateItemName(_ raw: String) throws -> String {
        guard !raw.isEmpty,
              raw != ".",
              raw != "..",
              !raw.contains("/"),
              !raw.contains("\\"),
              !raw.contains(":"),
              !raw.contains("\0"),
              !raw.contains("\n"),
              !raw.contains("\r") else {
            throw UploadPathError.invalidItemName
        }
        return raw
    }

    static func destinationRemotePath(parent: String, itemName: String) throws -> String {
        let safeParent = try validateRemotePath(parent)
        let safeName = try validateItemName(itemName)
        return safeParent.isEmpty ? safeName : "\(safeParent)/\(safeName)"
    }

    /// Builds the final `REMOTE:path` spec for execution. The remote name is
    /// mandatory here: persisted or retried jobs must not be able to turn a
    /// malformed destination into a local backend spec that escapes the root.
    static func uploadDestinationSpec(remoteName: String, path: String) throws -> String {
        let remote = try validateRemoteName(remoteName)
        guard !remote.isEmpty else { throw UploadPathError.invalidRemoteName }
        let safePath = try validateRemotePath(path)
        return safePath.isEmpty ? "\(remote):" : "\(remote):\(safePath)"
    }

    static func validateLocalSource(_ url: URL, isDirectory: Bool) throws {
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [
                .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isReadableKey
            ])
        } catch {
            throw UploadPathError.missingLocalSource
        }
        guard values.isSymbolicLink != true else { throw UploadPathError.symbolicLink }
        if isDirectory {
            guard values.isDirectory == true else { throw UploadPathError.localSourceChanged }
        } else {
            guard values.isRegularFile == true else { throw UploadPathError.localSourceChanged }
        }
        guard values.isReadable != false else { throw UploadPathError.missingLocalSource }
    }

    static func localItemSize(_ url: URL, isDirectory: Bool) -> Int64? {
        if !isDirectory {
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init)
        }
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return nil
        }
        var total: Int64 = 0
        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
            ) else {
                continue
            }
            guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}
