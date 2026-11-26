import Foundation

/// Анализ ссылки провайдером. Resolver не скачивает ресурс.
protocol LinkResolver: Sendable {
    var providerID: ProviderID { get }

    func canResolve(_ url: URL) -> Bool
    func normalize(_ url: URL) throws -> URL
    func resolve(_ url: URL) async throws -> ResolvedLink
}
