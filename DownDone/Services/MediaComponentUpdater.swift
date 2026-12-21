import Darwin
import Foundation
import Security

struct MediaComponentUpdater: Sendable {
    static let releasesAPI = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")!
    static let maximumBinarySize = 96 * 1_024 * 1_024

    enum ProgressStage: Sendable, Equatable {
        case downloading(fraction: Double?)
        case verifying
    }

    enum UpdateError: LocalizedError {
        case response
        case signature
        case integrity
        case executable

        var errorDescription: String? {
            switch self {
            case .response: L10n.t("The yt-dlp release could not be downloaded.")
            case .signature: L10n.t("The yt-dlp publisher signature could not be verified.")
            case .integrity: L10n.t("The downloaded yt-dlp file failed its integrity check.")
            case .executable: L10n.t("The downloaded yt-dlp version could not run on this Mac.")
            }
        }
    }

    private let session: URLSession
    private let runner: any ProcessRunning

    init(session: URLSession = URLSession(configuration: .ephemeral), runner: any ProcessRunning = ProcessRunner.shared) {
        self.session = session
        self.runner = runner
    }

    func latestVersion() async throws -> String {
        let data = try await fetch(Self.releasesAPI, limit: 1_000_000)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = object["tag_name"] as? String, Self.isReleaseVersion(tag),
              object["draft"] as? Bool == false, object["prerelease"] as? Bool == false else {
            throw UpdateError.response
        }
        return tag
    }

    func install(
        version: String,
        in store: YTDLPUpdateStore,
        onProgress: (@Sendable (ProgressStage) -> Void)? = nil
    ) async throws {
        guard Self.isReleaseVersion(version) else { throw UpdateError.response }
        onProgress?(.downloading(fraction: nil))
        let base = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/download/\(version)/")!
        async let checksums = fetch(base.appendingPathComponent("SHA2-256SUMS"), limit: 65_536)
        async let signature = fetch(base.appendingPathComponent("SHA2-256SUMS.sig"), limit: 8_192)
        let release = try await YTDLPUpdateStore.Release(version: version, checksums: checksums, signature: signature)
        guard let digest = release.verifiedDigest else { throw UpdateError.signature }

        let directory = try store.stagingDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("yt-dlp")
        guard FileManager.default.createFile(atPath: binary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw UpdateError.integrity
        }
        let file = try FileHandle(forWritingTo: binary)
        defer { try? file.close() }
        _ = try await fetch(
            base.appendingPathComponent(YTDLPReleaseSignature.assetName),
            limit: Self.maximumBinarySize,
            output: file,
            onProgress: { fraction in
                onProgress?(.downloading(fraction: fraction))
            }
        )
        try file.close()
        onProgress?(.verifying)
        guard await DependencyManager.sha256Hex(ofFileAt: binary) == digest else {
            throw UpdateError.integrity
        }
        guard MachOArchitecture.isCompatible(withHost: MachOArchitecture.architectures(ofFileAt: binary)) else {
            throw UpdateError.executable
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let result = try await runner.run(
            executableURL: binary, arguments: ["--ignore-config", "--version"], timeout: 15,
            environment: ["PATH": "/usr/bin:/bin", "HOME": directory.path], onOutput: nil
        )
        guard !result.timedOut, result.exitCode == 0,
              result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) == version else {
            throw UpdateError.executable
        }
        try Task.checkCancellation()
        try store.activate(release, stagedBinary: binary, digest: digest)
    }

    private func fetch(
        _ url: URL,
        limit: Int,
        output: FileHandle? = nil,
        onProgress: ((Double?) -> Void)? = nil
    ) async throws -> Data {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: output == nil ? 30 : 120
        )
        request.setValue("DownDone/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = http.url, finalURL.scheme == "https",
              ["api.github.com", "github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"].contains(finalURL.host ?? ""),
              response.expectedContentLength <= Int64(limit) else {
            throw UpdateError.response
        }
        var data = Data()
        var count = 0
        for try await byte in bytes {
            count += 1
            guard count <= limit else { throw UpdateError.response }
            data.append(byte)
            if let output, data.count == 64 * 1_024 {
                try output.write(contentsOf: data)
                data.removeAll(keepingCapacity: true)
                let fraction = response.expectedContentLength > 0
                    ? min(1.0, Double(count) / Double(response.expectedContentLength))
                    : nil
                onProgress?(fraction)
            }
        }
        guard count > 0 else { throw UpdateError.response }
        if let output {
            try output.write(contentsOf: data)
            return Data()
        }
        return data
    }

    static func isReleaseVersion(_ version: String) -> Bool {
        version.range(of: #"\A[0-9]{4}\.[0-9]{2}\.[0-9]{2}(?:\.[0-9]{1,3})?\z"#, options: .regularExpression) != nil
    }

    /// Сравнение датовых версий yt-dlp (2026.11.23): числовые компоненты.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = lhs.split(separator: ".").compactMap { Int($0.prefix(while: \.isNumber)) }
        let right = rhs.split(separator: ".").compactMap { Int($0.prefix(while: \.isNumber)) }
        let count = max(left.count, right.count)
        for index in 0..<count {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}

/// The signed manifest and the selected version are switched together. The
/// content-addressed executable has an immutable path for running downloads.
final class YTDLPUpdateStore: Sendable {
    static let shared = YTDLPUpdateStore {
        try ApplicationPaths.provider.applicationSupportDirectory()
            .appendingPathComponent("Components/yt-dlp", isDirectory: true)
    }

    struct Release: Codable, Sendable {
        let version: String
        let checksums: Data
        let signature: Data

        var verifiedDigest: String? {
            YTDLPReleaseSignature.verifiedDigest(checksums: checksums, signature: signature)
        }
    }

    private let root: @Sendable () throws -> URL

    init(root: @escaping @Sendable () throws -> URL) {
        self.root = root
    }

    func stagingDirectory() throws -> URL {
        let directory = try root().appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try SecureFiles.ensurePrivateDirectory(directory.deletingLastPathComponent())
        try SecureFiles.ensurePrivateDirectory(directory)
        return directory
    }

    func activeCandidate(newerThan minimum: String) -> (url: URL, version: String, digest: String)? {
        guard let directory = try? root(), let release = readSelection(in: directory),
              MediaComponentUpdater.isReleaseVersion(release.version),
              MediaComponentUpdater.compare(release.version, minimum) == .orderedDescending,
              let digest = release.verifiedDigest else { return nil }
        return (binary(named: digest, in: directory), release.version, digest)
    }

    fileprivate func activate(_ release: Release, stagedBinary: URL, digest: String) throws {
        try withSelectionLock { directory in
            if let current = readSelection(in: directory),
               MediaComponentUpdater.isReleaseVersion(current.version),
               current.verifiedDigest != nil,
               MediaComponentUpdater.compare(release.version, current.version) == .orderedAscending {
                throw MediaComponentUpdater.UpdateError.response
            }
            let destination = binary(named: digest, in: directory)
            guard rename(stagedBinary.path, destination.path) == 0 else {
                throw MediaComponentUpdater.UpdateError.integrity
            }
            try SecureFiles.writePrivateAtomic(try JSONEncoder().encode(release), to: selection(in: directory))
        }
    }

    func useBundledVersion() throws {
        try withSelectionLock { directory in
            try SecureFiles.writePrivateAtomic(Data("null".utf8), to: selection(in: directory))
        }
    }

    private func withSelectionLock<Result>(_ body: (URL) throws -> Result) throws -> Result {
        let directory = try root()
        try SecureFiles.ensurePrivateDirectory(directory)
        let descriptor = open(directory.appendingPathComponent(".selection.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw MediaComponentUpdater.UpdateError.integrity }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw MediaComponentUpdater.UpdateError.integrity }
        return try body(directory)
    }

    private func readSelection(in directory: URL) -> Release? {
        let preferred = selection(in: directory)
        let url = FileManager.default.fileExists(atPath: preferred.path) ? preferred : directory.appendingPathComponent("active.json")
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 100_001), data.count <= 100_000 else { return nil }
        return try? JSONDecoder().decode(Release.self, from: data)
    }

    private func selection(in directory: URL) -> URL {
        directory.appendingPathComponent("verified-update.json")
    }

    private func binary(named digest: String, in directory: URL) -> URL {
        directory.appendingPathComponent("yt-dlp-\(digest)")
    }
}

/// Detached, binary OpenPGP signatures used by the stable yt-dlp releases.
/// The RSA public key comes from yt-dlp's published key, fingerprint
/// AC0CBBE6848D6A873464AF4E57CF65933B5A7581. Key changes require an app update.
enum YTDLPReleaseSignature {
    static let assetName = "yt-dlp_macos"
    private static let publicKeyDER = """
    MIICCgKCAgEA9Kxfc4xjwLdLYZbeQtXm83HAFV+zW9b/nqkI5PlhGXUxE1QoN1gDOZ4AK5R3Zv32
    as1IDvqQGKwetBinoO331A3/ktFxShGXXkS2HgGqqioUom1WpQ47zgTs7bt1utOxyxE0AKgO8Ez7
    iLdlqpqS+tDSHMq9uy8apoHTd5jb2doizvmz9Jykfwvj4BPR+MrcsA2tdszMej5mQp1Tjjrul2RB
    ZnVMcXUPXxQ6nfS3ASmNiwznEmKNbGmNGFomVh7c1aGbtZDs450uRY6v8gRySyJgx+6TcR5u7Pz5
    2rq6ZkBbQxa7pLftpYQ56SlJhq/yP9yB6h/1/vZz6EuLoqkOR6W5QfASvuFn6WohIO+S577jj32S
    DymMl2v9AO0KIzMIDqw/PKM0/lQpCpJCfoo12e4BzY5nAWlHSiu3wyBDmCOty8nOkFpBkE4oBX30
    lF1hwwjvWlzYT93o6hVoBjLQlLK25HCZFrlmO6uQEcv9OR20jNyuA1PXqrZ8ZoldVkPJ17iPSYCU
    Eb4eT05J8uS7cas3Jqr1jvU4xwW67NeATxDvX3F8Si/whQW81w0r7wIAK3aqpTKJ3EP8onE5Xy+q
    syfBChYqlteEDE3QJ+krrmU6HVwk4iJ8KE+1o47hTyinb3x9Rj+G56nc058y8QkgyBLX8nz7CF/v
    RiOyZJP82Y0CAwEAAQ==
    """

    static func verifiedDigest(checksums: Data, signature: Data) -> String? {
        guard checksums.count <= 65_536, verify(checksums, signature: signature),
              let text = String(data: checksums, encoding: .utf8) else {
            return nil
        }
        let matches = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2,
                  fields[1] == assetName || fields[1] == "*\(assetName)",
                  fields[0].utf8.count == 64,
                  fields[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                return nil
            }
            return String(fields[0])
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func verify(_ document: Data, signature: Data) -> Bool {
        // The published signatures are one legacy-format tag 2 packet with a
        // two-octet length, containing a v4 binary document RSA signature.
        guard (12...8_192).contains(signature.count) else { return false }
        let packet = Array(signature)
        guard packet[0] == 0x89, number(packet, at: 1) == packet.count - 3,
              packet[3] == 4, packet[4] == 0, packet[5] == 1 else { return false }
        let algorithm: SecKeyAlgorithm
        switch packet[6] {
        case 8: algorithm = .rsaSignatureMessagePKCS1v15SHA256
        case 10: algorithm = .rsaSignatureMessagePKCS1v15SHA512
        default: return false
        }
        let hashedEnd = 9 + number(packet, at: 7)
        guard hashedEnd + 2 <= packet.count else { return false }
        let mpiOffset = hashedEnd + 4 + number(packet, at: hashedEnd)
        guard mpiOffset + 2 <= packet.count else { return false }
        let bitCount = number(packet, at: mpiOffset)
        let byteCount = (bitCount + 7) / 8
        guard bitCount > 0, bitCount <= 4_096, mpiOffset + 2 + byteCount == packet.count,
              let keyDER = Data(base64Encoded: publicKeyDER.replacingOccurrences(of: "\n", with: "")),
              let key = SecKeyCreateWithData(keyDER as CFData, [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
                kSecAttrKeySizeInBits as String: 4_096
              ] as CFDictionary, nil) else { return false }

        // OpenPGP v4 signs the document, the hashed fields and the trailer
        // 0x04, 0xff, followed by the length of those fields in network order.
        var message = document
        message.append(contentsOf: packet[3..<hashedEnd])
        message.append(contentsOf: [4, 0xFF])
        var hashedLength = UInt32(hashedEnd - 3).bigEndian
        withUnsafeBytes(of: &hashedLength) { message.append(contentsOf: $0) }
        var rsaSignature = Data(repeating: 0, count: 512 - byteCount)
        rsaSignature.append(contentsOf: packet[(mpiOffset + 2)...])
        return SecKeyVerifySignature(key, algorithm, message as CFData, rsaSignature as CFData, nil)
    }

    private static func number(_ bytes: [UInt8], at offset: Int) -> Int {
        Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
    }
}
