import CryptoKit
import Foundation

struct ComponentManifestEntry: Codable, Equatable, Sendable {
    let version: String
    let url: String
    let archiveSha256: String
    let binarySha256: String?
    let archiveMember: String?
    let sizeLimit: Int
}

struct ComponentsManifest: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let revision: Int
    let publishedAt: String
    let platforms: [String: [String: ComponentManifestEntry]]
}

struct ComponentUpdateOffer: Equatable, Sendable, Identifiable {
    enum Source: Equatable, Sendable {
        case signedManifest(ComponentManifestEntry)
        case ytdlpOfficial
    }

    let id: DependencyComponentID
    let currentVersion: String?
    let availableVersion: String
    let source: Source
}

enum ComponentsManifestError: LocalizedError, Equatable {
    case network
    case invalidSignature
    case rollbackDetected
    case invalidManifest

    var errorDescription: String? {
        switch self {
        case .network:
            L10n.t("Could not check for component updates.")
        case .invalidSignature:
            L10n.t("The component manifest signature could not be verified.")
        case .rollbackDetected:
            L10n.t("Ignored an outdated component manifest.")
        case .invalidManifest:
            L10n.t("The component manifest is invalid.")
        }
    }
}

struct ComponentsManifestUpdater: Sendable {
    static let manifestURL = URL(string: "https://github.com/nedkovsky/downdone/releases/download/components-manifest/components-manifest.json")!
    static let signatureURL = URL(string: "https://github.com/nedkovsky/downdone/releases/download/components-manifest/components-manifest.json.sig")!
    static let publicKeyBase64 = "HGmaOWmur8eYfHwmWUHesLdf/6luBF92cTuHYpHCHV0="
    static let domainPrefix = Data("DownDone-Components-Manifest-v1\n".utf8)
    /// Платформа в подписанном манифесте обновлений. Для Intel-сборок сервер
    /// пока публикует только arm64-ветку: отсутствие ключа означает «обновлений
    /// нет», а не повреждённый манифест.
    static var platformKey: String {
        MachOArchitecture.isIntel ? "macos-x86_64" : "macos-arm64"
    }
    static let maxManifestBytes = 256 * 1_024
    static let maxSignatureBytes = 1_024
    static let maxComponentSizeLimit = 300 * 1_024 * 1_024

    static let allowedHosts: Set<String> = [
        "downloads.rclone.org",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "ffmpeg.martin-riedl.de",
    ]

    private let session: URLSession

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    func fetchVerifiedManifest(minimumRevision: Int = 1) async throws -> ComponentsManifest {
        async let manifestData = fetch(Self.manifestURL, limit: Self.maxManifestBytes)
        async let sigData = fetch(Self.signatureURL, limit: Self.maxSignatureBytes)
        let (rawManifest, rawSig) = try await (manifestData, sigData)
        guard let sigText = String(data: rawSig, encoding: .utf8) else {
            throw ComponentsManifestError.invalidSignature
        }
        return try Self.verifyAndDecode(
            manifestData: rawManifest,
            signatureBase64: sigText,
            minimumRevision: minimumRevision
        )
    }

    static func verifyAndDecode(
        manifestData: Data,
        signatureBase64: String,
        publicKeyBase64: String = Self.publicKeyBase64,
        minimumRevision: Int = 1
    ) throws -> ComponentsManifest {
        guard !manifestData.isEmpty, manifestData.count <= maxManifestBytes else {
            throw ComponentsManifestError.invalidManifest
        }
        guard let pubBytes = Data(base64Encoded: publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              pubBytes.count == 32,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubBytes),
              let sigBytes = Data(base64Encoded: signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              sigBytes.count == 64 else {
            throw ComponentsManifestError.invalidSignature
        }
        var payload = Data(capacity: domainPrefix.count + manifestData.count)
        payload.append(domainPrefix)
        payload.append(manifestData)
        guard publicKey.isValidSignature(sigBytes, for: payload) else {
            throw ComponentsManifestError.invalidSignature
        }
        guard let manifest = try? JSONDecoder().decode(ComponentsManifest.self, from: manifestData),
              manifest.schemaVersion == 1,
              manifest.revision >= 1,
              !manifest.publishedAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ComponentsManifestError.invalidManifest
        }
        if manifest.revision < minimumRevision {
            throw ComponentsManifestError.rollbackDetected
        }
        if let platformEntries = manifest.platforms[platformKey] {
            for (_, entry) in platformEntries {
                try validateEntry(entry)
            }
        }
        return manifest
    }

    static func validateEntry(_ entry: ComponentManifestEntry) throws {
        let trimmedVersion = entry.version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedVersion.isEmpty,
              trimmedVersion.count <= 64,
              let url = URL(string: entry.url),
              url.scheme == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              allowedHosts.contains(host),
              isHex64(entry.archiveSha256),
              entry.binarySha256.map(isHex64) ?? true,
              (1_024...maxComponentSizeLimit).contains(entry.sizeLimit) else {
            throw ComponentsManifestError.invalidManifest
        }
        if let member = entry.archiveMember {
            guard !member.isEmpty,
                  !member.hasPrefix("/"),
                  !member.contains("\\"),
                  !member.split(separator: "/").contains("..") else {
                throw ComponentsManifestError.invalidManifest
            }
        }
    }

    static func availableUpdates(
        manifest: ComponentsManifest?,
        officialYTDLPVersion: String?,
        statuses: [ComponentStatus],
        descriptors: [DependencyComponentID: DependencyDescriptor],
        userOverriddenIDs: Set<DependencyComponentID>
    ) -> [DependencyComponentID: ComponentUpdateOffer] {
        var offers: [DependencyComponentID: ComponentUpdateOffer] = [:]
        let statusByID = Dictionary(uniqueKeysWithValues: statuses.map { ($0.id, $0) })

        if let platformEntries = manifest?.platforms[platformKey] {
            for id in ComponentInstaller.downloadableIDs {
                guard !userOverriddenIDs.contains(id),
                      let descriptor = descriptors[id],
                      let entry = platformEntries[id.rawValue],
                      (try? validateEntry(entry)) != nil else { continue }
                let installedVersion = statusByID[id]?.version ?? descriptor.pinnedVersion
                let baseline = compareVersions(installedVersion, descriptor.pinnedVersion) == .orderedDescending
                    ? installedVersion
                    : descriptor.pinnedVersion
                if compareVersions(entry.version, baseline) == .orderedDescending {
                    offers[id] = ComponentUpdateOffer(
                        id: id,
                        currentVersion: statusByID[id]?.version,
                        availableVersion: entry.version,
                        source: .signedManifest(entry)
                    )
                }
            }
        }

        if let officialYTDLPVersion,
           MediaComponentUpdater.isReleaseVersion(officialYTDLPVersion),
           !userOverriddenIDs.contains(.ytDlp),
           let descriptor = descriptors[.ytDlp] {
            let installedVersion = statusByID[.ytDlp]?.version ?? descriptor.pinnedVersion
            let baseline = compareVersions(installedVersion, descriptor.pinnedVersion) == .orderedDescending
                ? installedVersion
                : descriptor.pinnedVersion
            let existingOfferVersion = offers[.ytDlp]?.availableVersion
            let targetBaseline = existingOfferVersion.map {
                compareVersions($0, baseline) == .orderedDescending ? $0 : baseline
            } ?? baseline
            if compareVersions(officialYTDLPVersion, targetBaseline) == .orderedDescending {
                offers[.ytDlp] = ComponentUpdateOffer(
                    id: .ytDlp,
                    currentVersion: statusByID[.ytDlp]?.version,
                    availableVersion: officialYTDLPVersion,
                    source: .ytdlpOfficial
                )
            }
        }

        return offers
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = numericVersionParts(lhs)
        let right = numericVersionParts(rhs)
        let count = max(left.count, right.count)
        for index in 0..<count {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    private static func numericVersionParts(_ raw: String) -> [Int] {
        var parts: [Int] = []
        var current = ""
        for ch in raw {
            if ch.isASCII && ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                if let value = Int(current) { parts.append(value) }
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty, let value = Int(current) {
            parts.append(value)
        }
        return parts.isEmpty ? [0] : parts
    }

    private static func isHex64(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private func fetch(_ url: URL, limit: Int) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("DownDone/1.2 (macOS)", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let finalURL = http.url,
              finalURL.scheme == "https",
              let host = finalURL.host?.lowercased(),
              Self.allowedHosts.contains(host),
              response.expectedContentLength <= Int64(limit) else {
            throw ComponentsManifestError.network
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            guard data.count <= limit else { throw ComponentsManifestError.network }
        }
        guard !data.isEmpty else { throw ComponentsManifestError.network }
        return data
    }
}
