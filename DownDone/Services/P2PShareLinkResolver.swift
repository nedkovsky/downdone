import Foundation

/// Распознаватель одноразовых ссылок прямой P2P-передачи DownDone (`DownDone-P2P-v1`).
///
/// ВАЖНО (preview-safe):
/// - Не выполняет никаких сетевых запросов на этапе анализа ссылки,
///   поэтому одноразовая ссылка не потребляется и не помечается занятой
///   до явного нажатия пользователем кнопки «Скачать».
/// - `normalizedURL` всегда содержит ТОЛЬКО `redactedURL` (без `#secret`),
///   поэтому секрет никогда не попадает в `DownloadJob.sourcePath` и `download-history.json`.
/// - Исходная ссылка с `#secret` сохраняется только в оперативном `originalURL`
///   и передаётся движку через `transientSourceURL`.
struct P2PShareLinkResolver: LinkResolver {
    let providerID: ProviderID = .p2pShare
    private let allowLoopback: Bool

    init(allowLoopback: Bool = P2PShareLink.defaultAllowLoopback) {
        self.allowLoopback = allowLoopback
    }

    func canResolve(_ url: URL) -> Bool {
        P2PShareLink.isShareURL(url, allowLoopback: allowLoopback)
    }

    func normalize(_ url: URL) throws -> URL {
        let parsed = try P2PShareLink.parse(url, allowLoopback: allowLoopback)
        return parsed.redactedURL
    }

    func resolve(_ url: URL) async throws -> ResolvedLink {
        let parsed = try P2PShareLink.parse(url, allowLoopback: allowLoopback)
        let host = parsed.baseURL.host ?? P2PShareConstants.productionHost
        let prefix = String(parsed.sessionId.prefix(6))

        return ResolvedLink(
            providerID: .p2pShare,
            originalURL: parsed.shareableURL,
            normalizedURL: parsed.redactedURL,
            resourceType: .file,
            name: L10n.t("DownDone Direct Transfer"),
            size: nil,
            metadata: [
                "domain": host,
                "p2pShare": "true",
                "p2pSessionPrefix": prefix
            ],
            availableActions: [.download],
            payload: [:]
        )
    }
}
