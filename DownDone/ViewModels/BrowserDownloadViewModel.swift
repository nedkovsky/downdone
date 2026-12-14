import AppKit
import Combine
import Foundation

@MainActor
final class BrowserDownloadViewModel: ObservableObject {
    @Published var localError: String?
    private var isConfirming = false

    func confirm(
        manager: BrowserSessionManager,
        downloads: DownloadManager,
        preferredDirectory: URL? = nil,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard !isConfirming else {
            completion(false)
            return
        }
        guard let proposal = manager.proposal else {
            completion(false)
            return
        }
        isConfirming = true
        localError = nil

        let panel = NSOpenPanel()
        panel.title = L10n.t("Save Location")
        panel.message = L10n.f("Choose a destination folder for “%@”.", proposal.name)
        panel.prompt = L10n.t("Download")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false

        if let preferredDirectory {
            panel.directoryURL = preferredDirectory
        } else if let downloadsDirectory = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloadsDirectory
        }

        let handler: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self, weak manager] response in
            guard let self else {
                completion(false)
                return
            }
            defer { self.isConfirming = false }
            guard let manager else {
                completion(false)
                return
            }
            Task { @MainActor in
                guard response == .OK, let destinationDirectory = panel.url else {
                    completion(false)
                    return
                }

                let destination = destinationDirectory.appendingPathComponent(proposal.name, isDirectory: false)
                var allowOverwrite = false

                if FileManager.default.fileExists(atPath: destination.path) {
                    switch self.resolveConflict(name: proposal.name, destination: destination) {
                    case .cancel:
                        completion(false)
                        return
                    case .skip:
                        completion(false)
                        return
                    case .replace:
                        allowOverwrite = true
                    }
                }

                guard let request = manager.confirmPending(
                    destination: destination,
                    allowOverwrite: allowOverwrite
                ) else {
                    self.localError = L10n.t("Failed to prepare download. Open the page and try again.")
                    completion(false)
                    return
                }

                downloads.enqueue([request])
                completion(true)
            }
        }

        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    func confirmToDirectory(
        _ destinationDirectory: URL,
        manager: BrowserSessionManager,
        downloads: DownloadManager,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard !isConfirming else {
            completion(false)
            return
        }
        guard let proposal = manager.proposal else {
            completion(false)
            return
        }
        isConfirming = true
        defer { isConfirming = false }
        localError = nil

        let destination = destinationDirectory.appendingPathComponent(proposal.name, isDirectory: false)
        var allowOverwrite = false

        if FileManager.default.fileExists(atPath: destination.path) {
            switch resolveConflict(name: proposal.name, destination: destination) {
            case .cancel, .skip:
                completion(false)
                return
            case .replace:
                allowOverwrite = true
            }
        }

        guard let request = manager.confirmPending(
            destination: destination,
            allowOverwrite: allowOverwrite
        ) else {
            localError = L10n.t("Failed to prepare download. Open the page and try again.")
            completion(false)
            return
        }

        downloads.enqueue([request])
        completion(true)
    }

    func cancel(manager: BrowserSessionManager) {
        manager.cancelPendingDownload()
    }

    private enum ConflictChoice {
        case cancel
        case skip
        case replace
    }

    private func resolveConflict(name: String, destination: URL) -> ConflictChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("File already exists")
        alert.informativeText = L10n.f("“%@” already exists in the selected folder.\n\n%@\n\n“Cancel” keeps the browser open.", name, destination.path)
        alert.addButton(withTitle: L10n.t("Cancel"))
        alert.addButton(withTitle: L10n.t("Skip"))
        let replaceButton = alert.addButton(withTitle: L10n.t("Replace"))
        replaceButton.hasDestructiveAction = true

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .cancel
        case .alertSecondButtonReturn:
            return .skip
        default:
            return .replace
        }
    }
}
