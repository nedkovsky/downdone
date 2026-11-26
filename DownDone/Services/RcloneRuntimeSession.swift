import Darwin
import Foundation

/// Управляет каталогом временных конфигураций rclone для текущего запуска приложения.
/// Старые сессии удаляются только если их процесс-владелец завершён и ни один
/// живой процесс не ссылается на каталог через `--config`.
enum RcloneRuntimeSession {
    static let sessionDirectory: URL = {
        prepareSession()
    }()

    static func prepare() {
        _ = sessionDirectory
    }

    static func configDirectory() throws -> URL {
        let directory = sessionDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try SecureFiles.ensurePrivateDirectory(directory)
        return directory
    }

    private static func prepareSession() -> URL {
        let base = runtimeBaseDirectory()
        let session = base.appendingPathComponent(
            "session-\(UUID().uuidString)",
            isDirectory: true
        )

        do {
            try SecureFiles.ensurePrivateDirectory(session)
            let ownerFile = session.appendingPathComponent("owner.pid")
            try SecureFiles.createPrivateFile(
                at: ownerFile,
                contents: Data("\(getpid())\n".utf8)
            )
        } catch {
            // Если не удалось создать приватную сессию, работа приложения
            // не должна падать: rclone-команды сообщат об ошибке конфигурации.
        }

        cleanup(
            baseURL: base,
            currentSessionName: session.lastPathComponent,
            isPIDAlive: { pid in
                guard pid > 0 else { return false }
                if kill(pid, 0) == 0 { return true }
                return errno == EPERM
            },
            isPathInUse: { path in
                activeCommandLinesContain(path: path)
            }
        )

        return session
    }

    static func cleanup(
        baseURL: URL,
        currentSessionName: String,
        isPIDAlive: (Int32) -> Bool,
        isPathInUse: (String) -> Bool
    ) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: baseURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for entry in entries {
            guard entry.lastPathComponent != currentSessionName else { continue }
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }

            let name = entry.lastPathComponent
            let isSessionDirectory = name.hasPrefix("session-")
            let isLegacyDirectory = UUID(uuidString: name) != nil
            guard isSessionDirectory || isLegacyDirectory else { continue }

            if isPathInUse(entry.path) {
                continue
            }

            if isSessionDirectory {
                let ownerFile = entry.appendingPathComponent("owner.pid")
                if let data = try? Data(contentsOf: ownerFile),
                   let pidText = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   let pid = Int32(pidText),
                   isPIDAlive(pid) {
                    continue
                }
            }

            try? FileManager.default.removeItem(at: entry)
        }
    }

    private static func runtimeBaseDirectory() -> URL {
        let base = ApplicationPaths.dataDirectory()
        let root = base.appendingPathComponent("RuntimeConfigs", isDirectory: true)
        try? SecureFiles.ensurePrivateDirectory(root)
        return root
    }

    static func activeCommandLinesContain(path: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "command="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self)
            return text.contains(path)
        } catch {
            // Если проверить процессы не удалось, лучше не удалять каталог.
            return true
        }
    }
}
