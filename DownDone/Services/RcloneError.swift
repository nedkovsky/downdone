import Foundation

enum RcloneError: LocalizedError, Equatable {
    case notFound
    case launchFailed(String)
    case timedOut(seconds: Int)
    case commandFailed(message: String, exitCode: Int32)
    case invalidOutput(String)
    case noYandexRemotes
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notFound:
            L10n.t("rclone not found. Specify the executable path in Settings.")
        case .launchFailed(let details):
            L10n.f("Could not launch rclone. %@", details)
        case .timedOut(let seconds):
            L10n.f("rclone did not respond within %lld seconds. Check your internet connection and try again.", seconds)
        case .commandFailed(let message, let exitCode):
            message.isEmpty
                ? L10n.f("rclone exited with an error (code %lld).", Int(exitCode))
                : L10n.f("%@ (code %lld)", message, Int(exitCode))
        case .invalidOutput(let details):
            L10n.f("Could not parse rclone response. %@", details)
        case .noYandexRemotes:
            L10n.t("No Yandex Disk connections found in the rclone configuration.")
        case .cancelled:
            L10n.t("Operation cancelled.")
        }
    }

    var isAuthorizationFailure: Bool {
        guard case .commandFailed(let message, _) = self else { return false }
        return Self.isAuthorizationFailureMessage(message)
    }

    static func isAuthorizationFailureMessage(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("unauthorized")
            || lowered.contains("401")
            || lowered.contains("token")
            || lowered.contains("auth")
            || lowered.contains("invalid_grant")
            || lowered.contains("token expired")
            || lowered.contains("invalid refresh")
            || lowered.contains("config reconnect")
    }
}
