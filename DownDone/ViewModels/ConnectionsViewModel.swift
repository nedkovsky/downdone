import Combine
import Foundation

@MainActor
final class ConnectionsViewModel: ObservableObject {
    enum Status: Equatable {
        case idle
        case checking
        case success
        case failure(String)

        var isFailure: Bool {
            if case .failure = self { return true }
            return false
        }
    }

    @Published private(set) var statuses: [String: Status] = [:]

    func status(for account: Account) -> Status {
        statuses[account.id] ?? .idle
    }

    func check(_ account: Account, using accountManager: AccountManager) async {
        guard statuses[account.id] != .checking else { return }

        statuses[account.id] = .checking
        do {
            try await accountManager.check(account)
            statuses[account.id] = .success
        } catch is CancellationError {
            statuses[account.id] = .idle
        } catch {
            statuses[account.id] = .failure(error.localizedDescription)
        }
    }

    func checkAll(accounts: [Account], using accountManager: AccountManager) async {
        for account in accounts {
            await check(account, using: accountManager)
        }
    }

    func markSuccess(for account: Account) {
        statuses[account.id] = .success
    }

    func reset(account: Account) {
        statuses[account.id] = .idle
    }
}
