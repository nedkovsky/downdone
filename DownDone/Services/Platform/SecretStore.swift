import Foundation

/// Платформенная абстракция защищённого хранилища секретов.
///
/// macOS: Keychain через `KeychainStore`
/// (`kSecClassGenericPassword`, `WhenUnlockedThisDeviceOnly`).
/// Windows (будущее): Credential Manager / DPAPI.
protocol SecretStore: Sendable {
    func saveToken(_ token: String, for accountID: UUID) throws
    func readToken(for accountID: UUID) throws -> String?
    func deleteToken(for accountID: UUID) throws
}
