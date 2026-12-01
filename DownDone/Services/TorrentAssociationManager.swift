import AppKit
import Foundation
import UniformTypeIdentifiers

/// Manages the macOS default-application association for `.torrent` files and
/// persists whether the startup prompt has been dismissed.
@MainActor
final class TorrentAssociationManager {
    static let shared = TorrentAssociationManager()
    static let promptDismissedKey = "DownDone.torrentAssociationPromptDismissed"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var torrentType: UTType? {
        UTType(filenameExtension: "torrent") ?? UTType("org.bittorrent.torrent")
    }

    var allTorrentTypes: [UTType] {
        var types: [UTType] = []
        if let byExtension = UTType(filenameExtension: "torrent") {
            types.append(byExtension)
        }
        if let declared = UTType("org.bittorrent.torrent"), !types.contains(declared) {
            types.append(declared)
        }
        return types
    }

    var isPromptDismissed: Bool {
        get { defaults.bool(forKey: Self.promptDismissedKey) }
        set { defaults.set(newValue, forKey: Self.promptDismissedKey) }
    }

    func isDefaultTorrentHandler() -> Bool {
        guard let torrentType,
              let handlerURL = NSWorkspace.shared.urlForApplication(toOpen: torrentType) else {
            return false
        }
        return handlerURL.standardizedFileURL.resolvingSymlinksInPath()
            == Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
    }

    func currentTorrentHandlerName() -> String? {
        guard let torrentType,
              let handlerURL = NSWorkspace.shared.urlForApplication(toOpen: torrentType) else {
            return nil
        }
        let resolvedHandler = handlerURL.standardizedFileURL.resolvingSymlinksInPath()
        let currentBundle = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedHandler != currentBundle else { return nil }
        return FileManager.default.displayName(atPath: handlerURL.path)
            .replacingOccurrences(of: ".app", with: "")
    }

    func setAsDefaultTorrentHandler() async throws {
        let types = allTorrentTypes
        guard !types.isEmpty else { return }
        for type in types {
            try await NSWorkspace.shared.setDefaultApplication(
                at: Bundle.main.bundleURL,
                toOpen: type
            )
        }
    }
}
