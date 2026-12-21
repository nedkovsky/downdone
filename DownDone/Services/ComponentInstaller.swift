import Combine
import CryptoKit
import Foundation

final class DownloadedComponentStore: @unchecked Sendable {
    static let shared = DownloadedComponentStore()
    struct Selection: Codable {
        let version: String
        let sha256: String
        let executableName: String
        let installedAt: Date
    }
    func directory(for id: DependencyComponentID) throws -> URL {
        guard DependencyCatalog.bundled.contains(where: { $0.id == id }) else { throw InstallError.invalid }
        return try ApplicationPaths.provider.applicationSupportDirectory().appendingPathComponent("Components/\(id.rawValue)", isDirectory: true)
    }
    static func validFile(_ url: URL, digest: String) -> Bool {
        guard digest.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0, size <= 250 * 1_024 * 1_024,
              let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest
    }
    func candidate(for descriptor: DependencyDescriptor) -> URL? {
        selection(for: descriptor)?.url
    }

    func selection(for descriptor: DependencyDescriptor) -> (url: URL, selection: Selection)? {
        guard let dir = try? directory(for: descriptor.id) else { return nil }
        let active = dir.appendingPathComponent("active.json")
        guard let values = try? active.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0, size < 16_384,
              let data = try? Data(contentsOf: active), data.count < 16_384,
              let selection = try? JSONDecoder().decode(Selection.self, from: data),
              selection.executableName == descriptor.executableName,
              selection.sha256.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil else { return nil }
        let file = dir.appendingPathComponent(selection.sha256, isDirectory: true).appendingPathComponent(selection.executableName)
        return Self.validFile(file, digest: selection.sha256) ? (file, selection) : nil
    }
}

enum InstallError: LocalizedError {
    case invalid, integrity, executable, archive, aria2
    var errorDescription: String? {
        switch self {
        case .aria2: return L10n.t("aria2 is not available as an official macOS binary. Install it with Homebrew: brew install aria2, or choose a trusted executable manually.")
        case .invalid: return L10n.t("The component download failed or exceeded its size limit.")
        case .integrity: return L10n.t("The component failed its SHA-256 integrity check.")
        case .executable: return L10n.t("The component is incompatible with this Mac or failed its version check.")
        case .archive: return L10n.t("The component archive is unsafe or invalid.")
        }
    }
}

@MainActor final class ComponentInstaller: ObservableObject {
    /// rclone и QuickJS для Intel собраны из исходников для macOS 15 (официальные
    /// amd64-бинарники требуют macOS 26), поэтому в Intel-сборке они не
    /// скачиваются и поставляются только внутри bundle.
    nonisolated static var downloadableIDs: [DependencyComponentID] {
        MachOArchitecture.isIntel ? [.ytDlp, .ffmpeg, .ffprobe] : [.rclone, .ytDlp, .ffmpeg, .ffprobe, .quickJS]
    }
    nonisolated static func isDownloadable(_ id: DependencyComponentID) -> Bool {
        downloadableIDs.contains(id)
    }

    struct Progress { var fraction: Double?; var message: String; var running: Bool }
    @Published private(set) var progress: [DependencyComponentID: Progress] = [:]
    @Published private(set) var isInstallingMissing = false

    var isBusy: Bool {
        isInstallingMissing || progress.values.contains(where: { $0.running })
    }

    func setProgress(_ id: DependencyComponentID, fraction: Double?, message: String, running: Bool) {
        progress[id] = Progress(fraction: fraction, message: message, running: running)
    }

    private struct Release {
        let url: String; let archiveHash: String; let member: String?
    }
    private func release(_ id: DependencyComponentID) -> Release? {
        if MachOArchitecture.isIntel {
            switch id {
            case .ytDlp: return Release(url: "https://github.com/yt-dlp/yt-dlp/releases/download/2026.11.23/yt-dlp_macos", archiveHash: DependencyCatalog.ytDlpDescriptor.bundledSHA256, member: nil)
            case .ffmpeg: return Release(url: "https://ffmpeg.martin-riedl.de/download/macos/amd64/1767299902_N-122320-g38e89fe502/ffmpeg.zip", archiveHash: "6f0736d424b7426f8cbb7bba5c5448d94c976c138c669593b1f40ba534ed192f", member: "ffmpeg")
            case .ffprobe: return Release(url: "https://ffmpeg.martin-riedl.de/download/macos/amd64/1767299902_N-122320-g38e89fe502/ffprobe.zip", archiveHash: "46852ce00ae6f722ed30be269f310ea96c106a4246f2905d3147c5e02293081c", member: "ffprobe")
            default: return nil
            }
        }
        switch id {
        case .rclone: return Release(url: "https://downloads.rclone.org/v1.76.0/rclone-v1.76.0-osx-arm64.zip", archiveHash: "e72dc90b70f4947a7b72b61bde4a4fbba5777b2874fb448951ffdde67ebd0ab7", member: "rclone-v1.76.0-osx-arm64/rclone")
        case .ytDlp: return Release(url: "https://github.com/yt-dlp/yt-dlp/releases/download/2026.11.23/yt-dlp_macos", archiveHash: DependencyCatalog.ytDlpDescriptor.bundledSHA256, member: nil)
        case .ffmpeg: return Release(url: "https://ffmpeg.martin-riedl.de/download/macos/arm64/1795261780_N-129157-g9ced9e345c/ffmpeg.zip", archiveHash: "db5027ab3575f9bf74440033c3ba7b773caa49c4283c09fd724ef3842c74fc75", member: "ffmpeg")
        case .ffprobe: return Release(url: "https://ffmpeg.martin-riedl.de/download/macos/arm64/1795261780_N-129157-g9ced9e345c/ffprobe.zip", archiveHash: "0369790df0499904599c52801cb19934c6c99119b6d8fdc6d2c55990e3ef1d21", member: "ffprobe")
        case .quickJS: return Release(url: "https://github.com/quickjs-ng/quickjs/releases/download/v0.18.0/qjs-darwin-arm64", archiveHash: DependencyCatalog.quickJSDescriptor.bundledSHA256, member: nil)
        default: return nil
        }
    }

    func installMissing() async {
        guard !isInstallingMissing else { return }
        isInstallingMissing = true
        defer { isInstallingMissing = false }

        for id in Self.downloadableIDs {
            if DependencyManager.shared.status(for: id).isAvailable {
                continue
            }
            await install(id)
            await DependencyManager.shared.validate(id, waitForCurrent: true)
        }
        await DependencyManager.shared.validateAll()
    }

    func install(_ id: DependencyComponentID) async {
        guard let descriptor = DependencyManager.shared.descriptor(for: id),
              let release = release(id) else {
            progress[id] = Progress(fraction: nil, message: InstallError.invalid.localizedDescription, running: false)
            return
        }
        let limit = (id == .ffmpeg || id == .ffprobe ? 250 : 96) * 1_024 * 1_024
        let entry = ComponentManifestEntry(
            version: descriptor.pinnedVersion,
            url: release.url,
            archiveSha256: release.archiveHash,
            binarySha256: descriptor.bundledSHA256,
            archiveMember: release.member,
            sizeLimit: limit
        )
        _ = await installManifestUpdate(id, entry: entry)
    }

    @discardableResult
    func installManifestUpdate(_ id: DependencyComponentID, entry: ComponentManifestEntry) async -> Bool {
        guard progress[id]?.running != true else { return false }
        progress[id] = Progress(fraction: nil, message: L10n.t("Downloading…"), running: true)
        do {
            guard id != .aria2 else { throw InstallError.aria2 }
            try ComponentsManifestUpdater.validateEntry(entry)
            guard let descriptor = DependencyManager.shared.descriptor(for: id),
                  let url = URL(string: entry.url) else { throw InstallError.invalid }
            let directory = try DownloadedComponentStore.shared.directory(for: id)
            try SecureFiles.ensurePrivateDirectory(directory)
            let stage = directory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
            try SecureFiles.ensurePrivateDirectory(stage)
            defer { try? FileManager.default.removeItem(at: stage) }
            let archive = stage.appendingPathComponent("download")
            FileManager.default.createFile(atPath: archive.path, contents: nil)
            let output = try FileHandle(forWritingTo: archive)
            defer { try? output.close() }
            let session = URLSession(configuration: .ephemeral, delegate: ComponentRedirectDelegate(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(from: url)
            let limit = min(entry.sizeLimit, ComponentsManifestUpdater.maxComponentSizeLimit)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let final = http.url, ComponentRedirectDelegate.allowed(final),
                  response.expectedContentLength <= Int64(limit) else { throw InstallError.invalid }
            var buffer = Data(); var count = 0
            for try await byte in bytes {
                count += 1
                guard count <= limit else { throw InstallError.invalid }
                buffer.append(byte)
                if buffer.count >= 65_536 {
                    try output.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true)
                    progress[id] = Progress(fraction: response.expectedContentLength > 0 ? Double(count) / Double(response.expectedContentLength) : nil, message: L10n.t("Downloading…"), running: true)
                }
            }
            try output.write(contentsOf: buffer); try output.close()
            guard count > 0, DownloadedComponentStore.validFile(archive, digest: entry.archiveSha256) else { throw InstallError.integrity }
            progress[id] = Progress(fraction: nil, message: L10n.t("Verifying…"), running: true)
            let binary = stage.appendingPathComponent(descriptor.executableName)
            if let member = entry.archiveMember {
                let listing = try await ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/zipinfo"), arguments: ["-1", archive.path], timeout: 15, environment: nil, onOutput: nil)
                let entries = listing.stdoutText.split(whereSeparator: \.isNewline).map(String.init)
                guard listing.exitCode == 0, entries.filter({ $0 == member }).count == 1,
                      entries.allSatisfy({ !$0.hasPrefix("/") && !$0.contains("\\") && !$0.split(separator: "/").contains("..") }) else { throw InstallError.archive }
                let verbose = try await ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/zipinfo"), arguments: ["-l", archive.path], timeout: 15, environment: nil, onOutput: nil)
                guard verbose.exitCode == 0, !verbose.stdoutText.split(whereSeparator: \.isNewline).contains(where: { $0.first == "l" }) else { throw InstallError.archive }
                // Extract only the named entry to stdout, never paths from the archive.
                let extracted = try await ProcessRunner.shared.run(executableURL: URL(fileURLWithPath: "/usr/bin/unzip"), arguments: ["-p", archive.path, member], timeout: 60, environment: nil, outputLimit: 250 * 1_024 * 1_024, onOutput: nil)
                guard extracted.exitCode == 0, !extracted.timedOut else { throw InstallError.archive }
                try extracted.stdout.write(to: binary)
            } else {
                try FileManager.default.moveItem(at: archive, to: binary)
            }
            let binaryHash: String
            if let expectedBinaryHash = entry.binarySha256 {
                guard DownloadedComponentStore.validFile(binary, digest: expectedBinaryHash) else { throw InstallError.integrity }
                binaryHash = expectedBinaryHash
            } else {
                guard let computed = await DependencyManager.sha256Hex(ofFileAt: binary) else { throw InstallError.integrity }
                binaryHash = computed
            }
            guard MachOArchitecture.isCompatible(withHost: MachOArchitecture.architectures(ofFileAt: binary)) else { throw InstallError.executable }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            let probe = try await ProcessRunner.shared.run(executableURL: binary, arguments: descriptor.versionArguments, timeout: 15, environment: ["PATH": "/usr/bin:/bin", "HOME": stage.path], onOutput: nil)
            let probeText = probe.stdoutText + "\n" + probe.stderrText
            guard probe.exitCode == 0, !probe.timedOut,
                  descriptor.versionOutputNeedle.isEmpty || probeText.lowercased().contains(descriptor.versionOutputNeedle.lowercased()) else {
                throw InstallError.executable
            }
            let destination = directory.appendingPathComponent(binaryHash, isDirectory: true)
            let existing = destination.appendingPathComponent(descriptor.executableName)
            let prepared = stage.appendingPathComponent("prepared", isDirectory: true)
            try FileManager.default.createDirectory(at: prepared, withIntermediateDirectories: false)
            try FileManager.default.moveItem(at: binary, to: prepared.appendingPathComponent(descriptor.executableName))
            if FileManager.default.fileExists(atPath: destination.path) {
                guard DownloadedComponentStore.validFile(existing, digest: binaryHash) else { throw InstallError.integrity }
            } else {
                try FileManager.default.moveItem(at: prepared, to: destination)
            }
            if id == .ytDlp {
                let legacy = directory.appendingPathComponent("active.json")
                let separate = directory.appendingPathComponent("verified-update.json")
                if !FileManager.default.fileExists(atPath: separate.path), let data = try? Data(contentsOf: legacy),
                   (try? JSONDecoder().decode(YTDLPUpdateStore.Release.self, from: data)) != nil {
                    try SecureFiles.writePrivateAtomic(data, to: separate)
                }
            }
            let selection = DownloadedComponentStore.Selection(version: entry.version, sha256: binaryHash, executableName: descriptor.executableName, installedAt: Date())
            try SecureFiles.writePrivateAtomic(try JSONEncoder().encode(selection), to: directory.appendingPathComponent("active.json"))
            progress[id] = Progress(fraction: 1, message: L10n.t("Updated"), running: false)
            return true
        } catch {
            progress[id] = Progress(fraction: nil, message: error.localizedDescription, running: false)
            return false
        }
    }
    func removeDownloaded(_ id: DependencyComponentID) throws {
        guard let descriptor = DependencyManager.shared.descriptor(for: id), let candidate = DownloadedComponentStore.shared.candidate(for: descriptor) else { throw InstallError.invalid }
        let dir = try DownloadedComponentStore.shared.directory(for: id)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("active.json"))
        try FileManager.default.removeItem(at: candidate.deletingLastPathComponent())
        progress[id] = nil
    }
}

private final class ComponentRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static func allowed(_ url: URL) -> Bool {
        url.scheme == "https" && ["downloads.rclone.org", "github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com", "api.github.com", "ffmpeg.martin-riedl.de"].contains(url.host ?? "")
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(Self.allowed) == true ? request : nil)
    }
}
