import Foundation

struct YandexLinkResolver: LinkResolver, Sendable {
    let providerID: ProviderID = .yandexDisk
    let api: any YandexPublicAPIProtocol

    init(api: any YandexPublicAPIProtocol = YandexPublicAPI.shared) {
        self.api = api
    }

    func canResolve(_ url: URL) -> Bool {
        (try? normalize(url)) != nil
    }

    func normalize(_ url: URL) throws -> URL {
        let normalized = try PublicURLPolicy.normalizePublicLink(url.absoluteString)
        guard let normalizedURL = URL(string: normalized) else {
            throw PublicAPIError.invalidLink
        }
        return normalizedURL
    }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        let normalizedURL = try normalize(url)
        let publicKey = normalizedURL.absoluteString
        let resource = try await api.resource(publicKey: publicKey, path: "/")

        let resourceType: LinkResourceType = resource.isDirectory ? .folder : .file
        let actions: LinkAvailableActions = resource.isDirectory
            ? [.browse, .download]
            : [.download]

        var metadata: [String: String] = [:]
        if let mime = resource.mimeType {
            metadata["mimeType"] = mime
        }
        if let modified = resource.modified {
            metadata["modified"] = ISO8601DateFormatter().string(from: modified)
        }
        if let publicURL = resource.publicURL {
            metadata["publicURL"] = publicURL
        }
        if let md5 = resource.md5, !md5.isEmpty {
            metadata["md5"] = md5
        }
        if let sha256 = resource.sha256, !sha256.isEmpty {
            metadata["sha256"] = sha256
        }

        return ResolvedLink(
            providerID: providerID,
            originalURL: url,
            normalizedURL: normalizedURL,
            resourceType: resourceType,
            name: resource.name,
            size: resource.size,
            metadata: metadata,
            availableActions: actions,
            payload: ["publicKey": publicKey]
        )
    }
}
