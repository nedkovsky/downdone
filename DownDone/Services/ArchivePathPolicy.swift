import Darwin
import Foundation

/// Strict path & filesystem safety policy for archive extraction.
/// Treats archive entries as untrusted input: blocks Zip Slip, absolute/drive/UNC paths,
/// alternate data streams, symlinks, reparse points, Windows reserved names, and trailing dots/spaces.
enum ArchivePathPolicy {
    static let maxPathDepth = 32
    static let maxTotalPathBytes = 240

    private static let windowsReservedNames: Set<String> = [
        "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"
    ]
    private static let forbiddenChars = CharacterSet(charactersIn: "<>:\"/\\|?*")

    /// Validates an archive entry's raw decoded relative path and returns clean relative path components.
    /// Does NOT strip `..` or leading `/` before validation — rejects them immediately.
    static func validateRelativePath(rawPath: String, isDirectory: Bool, isSymlink: Bool) throws -> [String] {
        if isSymlink {
            throw ArchiveError.symlinkUnsupported(rawPath)
        }
        guard !rawPath.isEmpty else {
            throw ArchiveError.unsafePath(rawPath)
        }
        guard !rawPath.contains("\0") else {
            throw ArchiveError.unsafePath("NUL byte in path")
        }
        // Block Unix absolute paths, Windows UNC (`\\...`), and drive prefixes (`C:...`)
        if rawPath.hasPrefix("/") || rawPath.hasPrefix("\\") {
            throw ArchiveError.unsafePath(rawPath)
        }
        let scalars = Array(rawPath.unicodeScalars)
        if scalars.count >= 2, scalars[1] == ":" {
            let first = scalars[0]
            if (first >= "A" && first <= "Z") || (first >= "a" && first <= "z") {
                throw ArchiveError.unsafePath(rawPath)
            }
        }
        // Strip leading "./" ONLY if first segment is literally "." before checking segments,
        // or inspect every raw split segment directly:
        var normalized = rawPath.replacingOccurrences(of: "\\", with: "/")
        if isDirectory, normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        while normalized.hasPrefix("./") {
            normalized.removeFirst(2)
        }

        let components = normalized.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw ArchiveError.unsafePath(rawPath)
        }
        guard components.count <= maxPathDepth else {
            throw ArchiveError.unsafePath("Path nesting exceeds maximum depth (\(maxPathDepth))")
        }

        var totalBytes = 0
        for (idx, component) in components.enumerated() {
            try validateComponent(component, rawPath: rawPath)
            if idx > 0 { totalBytes += 1 }
            totalBytes += component.utf8.count
        }
        guard totalBytes <= maxTotalPathBytes else {
            throw ArchiveError.unsafePath("Path length exceeds maximum (\(maxTotalPathBytes) bytes)")
        }
        return components
    }

    static func validateComponent(_ component: String, rawPath: String) throws {
        guard !component.isEmpty,
              !component.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ArchiveError.unsafePath(rawPath)
        }
        guard component != ".", component != ".." else {
            throw ArchiveError.unsafePath(rawPath)
        }
        guard !component.hasPrefix("~") else {
            throw ArchiveError.unsafePath(rawPath)
        }
        if component.hasSuffix(" ") || component.hasSuffix(".") {
            throw ArchiveError.unsafePath(component)
        }
        for scalar in component.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F {
                throw ArchiveError.unsafePath(rawPath)
            }
            // Reject Unicode BiDi overrides (filename spoofing)
            if v == 0x061C || v == 0x200E || v == 0x200F
                || (0x202A...0x202E).contains(v)
                || (0x2066...0x2069).contains(v) {
                throw ArchiveError.unsafePath(rawPath)
            }
            if forbiddenChars.contains(scalar) {
                throw ArchiveError.unsafePath(component)
            }
        }
        if isWindowsReservedName(component) {
            throw ArchiveError.unsafePath(component)
        }
    }

    static func isWindowsReservedName(_ component: String) -> Bool {
        let stem = (component.split(separator: ".").first.map(String.init) ?? "")
            .trimmingCharacters(in: .whitespaces)
            .uppercased()
        if windowsReservedNames.contains(stem) {
            return true
        }
        for prefix in ["COM", "LPT"] where stem.hasPrefix(prefix) {
            let rest = String(stem.dropFirst(prefix.count))
            if ["1", "2", "3", "4", "5", "6", "7", "8", "9", "¹", "²", "³"].contains(rest) {
                return true
            }
        }
        return false
    }

    /// Resolves and verifies that a sequence of safe components stays strictly inside `destinationRoot`
    /// and contains zero symlinks along existing parent segments.
    static func resolveAndVerifyNoSymlinks(
        components: [String],
        inside destinationRoot: URL
    ) throws -> URL {
        guard !components.isEmpty else { throw ArchiveError.unsafePath(destinationRoot.path) }
        let canonicalRoot = try SecureFiles.canonicalPath(destinationRoot.path)
        let rootURL = URL(fileURLWithPath: canonicalRoot, isDirectory: true)
        var current = rootURL
        var deepestExisting = rootURL
        var sawMissing = false

        for (index, comp) in components.enumerated() {
            try validateComponent(comp, rawPath: comp)
            current.appendPathComponent(comp, isDirectory: index < components.count - 1)
            var lst = Darwin.stat()
            if lstat(current.path, &lst) == 0 {
                if sawMissing {
                    throw ArchiveError.unsafePath(current.path)
                }
                if (lst.st_mode & S_IFMT) == S_IFLNK {
                    throw ArchiveError.symlinkUnsupported(current.path)
                }
                guard index == components.count - 1 || (lst.st_mode & S_IFMT) == S_IFDIR else {
                    throw ArchiveError.unsafePath(current.path)
                }
                deepestExisting = current
            } else {
                guard errno == ENOENT else { throw ArchiveError.unsafePath(current.path) }
                sawMissing = true
            }
        }
        // Compare realpath on both sides, including an existing overwrite target.
        // Foundation may shorten /private/var to /var only for an existing file.
        // Any missing suffix consists solely of validated single path components.
        let resolved = try SecureFiles.canonicalPath(deepestExisting.path)
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard resolved == canonicalRoot || resolved.hasPrefix(prefix) else {
            throw ArchiveError.unsafePath(current.path)
        }
        return current
    }

    /// Deterministically disambiguates case-insensitive or duplicate path collisions within a single extraction batch.
    static func deduplicateCaseInsensitivePath(_ components: [String], usedLowerPaths: inout Set<String>) -> [String] {
        var candidate = components
        let key = candidate.joined(separator: "/").lowercased()
        if usedLowerPaths.insert(key).inserted {
            return candidate
        }
        let last = candidate.removeLast()
        let ns = last as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? last : ns.deletingPathExtension
        var counter = 2
        while true {
            let renamed = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let next = candidate + [renamed]
            let nextKey = next.joined(separator: "/").lowercased()
            if usedLowerPaths.insert(nextKey).inserted {
                return next
            }
            counter += 1
        }
    }
}
