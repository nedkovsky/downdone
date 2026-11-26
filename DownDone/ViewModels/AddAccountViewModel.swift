import Combine
import Foundation

@MainActor
final class AddAccountViewModel: ObservableObject {
    enum Verification: Equatable {
        case idle
        case checking
        case success
        case failure(String)

        var isSuccess: Bool {
            self == .success
        }

        var isChecking: Bool {
            self == .checking
        }
    }

    @Published var displayName: String = ""
    @Published var token: String = ""
    @Published var isTokenVisible = false
    @Published private(set) var verification: Verification = .idle
    @Published private(set) var isSaving = false
    @Published var errorMessage: String?
    @Published var showingUnverifiedConfirmation = false

    var canVerify: Bool {
        !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !verification.isChecking
            && !isSaving
    }

    var canSave: Bool { canVerify }

    func resetVerification() {
        if !verification.isChecking {
            verification = .idle
        }
        errorMessage = nil
    }

    func verify(using accountManager: AccountManager) async {
        guard canVerify else { return }

        verification = .checking
        errorMessage = nil

        do {
            try await accountManager.validateToken(token)
            verification = .success
        } catch is CancellationError {
            verification = .idle
        } catch {
            verification = .failure(Self.friendlyMessage(for: error))
        }
    }

    /// Возвращает true, если можно сохранять сразу.
    func requestSave() -> Bool {
        guard canSave else { return false }
        if verification.isSuccess {
            return true
        }
        showingUnverifiedConfirmation = true
        return false
    }

    func save(using accountManager: AccountManager) async -> Account? {
        guard canSave else { return nil }

        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        do {
            let account = try accountManager.addAccount(displayName: displayName, token: token)
            token = ""
            verification = .idle
            return account
        } catch {
            errorMessage = Self.friendlyMessage(for: error)
            return nil
        }
    }

    static func friendlyMessage(for error: Error) -> String {
        if let accountError = error as? AccountError {
            return accountError.localizedDescription
        }

        if let rcloneError = error as? RcloneError {
            if rcloneError.isAuthorizationFailure {
                return L10n.t("Failed to sign in. Check that the token is valid and has access to Yandex Disk.")
            }

            switch rcloneError {
            case .timedOut, .launchFailed:
                return L10n.t("Could not reach Yandex Disk. Check your network and try again.")
            case .invalidOutput:
                return L10n.t("rclone could not use the provided token. Check the token format.")
            case .commandFailed(let message, _):
                let lowered = message.lowercased()
                if ["timeout", "connection", "network", "no such host", "temporary failure", "tls"].contains(
                    where: { lowered.contains($0) }
                ) {
                    return L10n.t("Could not reach Yandex Disk. Check your network and try again.")
                }
                return message
            case .notFound, .noYandexRemotes, .cancelled:
                return rcloneError.localizedDescription
            }
        }

        return error.localizedDescription
    }
}
