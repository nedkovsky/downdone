import AppKit
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: NSViewController {
    private var started = false

    override func loadView() {
        view = NSView()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !started, let context = extensionContext else { return }
        started = true
        Task {
            do {
                try await openShare(context)
                context.completeRequest(returningItems: nil)
            } catch {
                context.cancelRequest(withError: error)
            }
        }
    }

    private func openShare(_ context: NSExtensionContext) async throws {
        let providers = context.inputItems.compactMap { $0 as? NSExtensionItem }
            .flatMap { $0.attachments ?? [] }
        guard (1...100).contains(providers.count) else { throw CocoaError(.fileReadUnsupportedScheme) }
        var items: [URLQueryItem] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let url = try await selectedFile(from: provider)
            items.append(URLQueryItem(name: "file", value: url.path))
        }
        var handoff = URLComponents()
        handoff.scheme = "downdone"
        handoff.host = "share-files"
        handoff.queryItems = items
        guard !items.isEmpty, let url = handoff.url else { throw CocoaError(.fileReadUnsupportedScheme) }

        // The plug-in is embedded at DownDone.app/Contents/PlugIns.
        let appURL = Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration)
    }

    private func selectedFile(from provider: NSItemProvider) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let url = item as? URL ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                guard let url, url.isFileURL else {
                    continuation.resume(throwing: CocoaError(.fileReadUnsupportedScheme))
                    return
                }
                continuation.resume(returning: url)
            }
        }
    }
}
