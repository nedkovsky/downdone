import Combine
import Foundation

/// Модель формы подключения облачного провайдера (этап 7A).
/// Состояния: ввод → авторизация в системном браузере → проверка → сохранение.
/// Токены не отображаются, не логируются и не попадают в UserDefaults/историю.
@MainActor
final class AddCloudAccountViewModel: ObservableObject {
    enum Stage: Equatable {
        case input
        case authorizing
        case validating
        case readyToSave
        case failure(String)
        case saved

        var isBusy: Bool {
            self == .authorizing || self == .validating
        }
    }

    let profile: CloudProviderProfile
    /// Переподключение существующего аккаунта: секреты заменяются,
    /// идентификатор и история загрузок сохраняются.
    private let existingAccount: Account?

    @Published var displayName: String
    @Published var clientID: String = ""
    @Published var clientSecret: String = ""
    @Published var isClientSecretVisible = false
    /// OneDrive: personal | business.
    @Published var oneDriveType: String = "personal"
    @Published private(set) var stage: Stage = .input
    @Published private(set) var statusText: String?
    @Published var errorMessage: String?
    @Published var isSaving = false

    private let oauth = CloudOAuthService()
    private var cancellables: Set<AnyCancellable> = []
    private var obtainedCredentials: CloudAccountCredentials?

    init(profile: CloudProviderProfile, existingAccount: Account? = nil) {
        self.profile = profile
        self.existingAccount = existingAccount
        self.displayName = existingAccount?.displayName ?? profile.displayName

        // Статус авторизации (NOTICE rclone без секретов) — в интерфейс.
        oauth.$statusText
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                self?.statusText = text
            }
            .store(in: &cancellables)
    }

    var isReconnect: Bool {
        existingAccount != nil
    }

    var canAuthorize: Bool {
        guard stage != .authorizing, stage != .validating, !isSaving else { return false }
        if profile.requiresClientCredentials {
            return !clientID.trimmingCharacters(in: .whitespaces).isEmpty
                && !clientSecret.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return true
    }

    var hasObtainedToken: Bool {
        obtainedCredentials != nil
    }

    /// Предзаполняет Client ID и Client Secret при переподключении, чтобы
    /// пользователю не пришлось копировать их из Google Cloud Console заново.
    func loadExistingCredentialsIfNeeded(using accountManager: AccountManager) async {
        guard profile.requiresClientCredentials,
              let existingAccount,
              clientID.isEmpty,
              clientSecret.isEmpty else {
            return
        }
        guard let existing = await accountManager.existingClientCredentials(for: existingAccount) else {
            return
        }
        if clientID.isEmpty && clientSecret.isEmpty {
            clientID = existing.clientID
            clientSecret = existing.clientSecret
        }
    }

    // MARK: - Authorize

    func authorizeUsingSystemBrowser(executableURL: URL) {
        guard canAuthorize else { return }
        stage = .authorizing
        errorMessage = nil

        let profile = profile
        let clientID = profile.requiresClientCredentials
            ? clientID.trimmingCharacters(in: .whitespaces) : nil
        let clientSecret = profile.requiresClientCredentials
            ? clientSecret.trimmingCharacters(in: .whitespaces) : nil
        let driveType = profile.offersDriveTypeChoice ? oneDriveType : nil

        oauth.authorize(
            profile: profile,
            executableURL: executableURL,
            clientID: clientID,
            clientSecret: clientSecret,
            driveType: driveType
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let tokenJSON):
                self.obtainedCredentials = CloudAccountCredentials(
                    tokenJSON: tokenJSON,
                    clientID: clientID,
                    clientSecret: clientSecret,
                    options: profile.authorizeOptions(
                        clientID: clientID,
                        clientSecret: clientSecret,
                        driveType: driveType
                    )
                )
                self.stage = .validating
            case .failure(let error):
                self.errorMessage = error.errorDescription
                self.stage = .failure(error.errorDescription ?? L10n.t("Authorization was not completed."))
                if case .cancelled = error {} else {
                    self.obtainedCredentials = nil
                }
            }
        }
    }

    func cancelAuthorization() {
        oauth.cancel()
        stage = .input
    }

    // MARK: - Validate & save

    func validateIfNeeded(using accountManager: AccountManager) async -> Bool {
        guard var credentials = obtainedCredentials else { return false }
        stage = .validating
        errorMessage = nil

        // OneDrive: rclone НЕ может создать remote без drive_id.
        // Получаем его из Graph API обязательным фронтом — при неудаче
        // показываем понятную ошибку вместо сырого выхлопа rclone.
        if profile.providerID == .oneDrive && credentials.options["drive_id"] == nil {
            guard let accessToken = OneDriveDriveInfo.accessToken(fromTokenJSON: credentials.tokenJSON) else {
                let message = L10n.t("Error: access_token was not returned in the OneDrive authorization response. Try reconnecting the account.")
                stage = .failure(message)
                errorMessage = message
                return false
            }

            do {
                let drive = try await OneDriveDriveInfo.fetch(accessToken: accessToken)
                credentials.options["drive_id"] = drive.driveID
                credentials.options["drive_type"] = drive.driveType
                obtainedCredentials = credentials
            } catch {
                let message = L10n.f("Failed to get OneDrive drive ID: %@ Make sure you have an internet connection and try reconnecting the account.", error.localizedDescription)
                stage = .failure(message)
                errorMessage = message
                return false
            }
        }

        do {
            try await accountManager.validateCloudCredentials(
                providerID: profile.providerID,
                credentials: credentials
            )
            stage = .readyToSave
            return true
        } catch is CancellationError {
            stage = .input
            return false
        } catch {
            let message = error.localizedDescription
            stage = .failure(message)
            errorMessage = message
            return false
        }
    }

    /// Подключение облачного провайдера (Google Drive, Dropbox, OneDrive).
    /// Google Drive требует собственные Client ID/Secret (встроенный клиент
    /// rclone для Drive выводится из эксплуатации в 2026 году).
    /// OneDrive дополнительно требует drive_id: он получается из Graph API
    /// после авторизации (rclone не умеет без него создавать remote).
    func saveUsing(accountManager: AccountManager) async -> Account? {
        guard var credentials = obtainedCredentials else { return nil }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !isSaving else { return nil }

        isSaving = true
        defer { isSaving = false }

        // OneDrive: получить drive_id из Graph API до сохранения.
        if profile.providerID == .oneDrive,
           let accessToken = OneDriveDriveInfo.accessToken(fromTokenJSON: credentials.tokenJSON) {
            do {
                let drive = try await OneDriveDriveInfo.fetch(accessToken: accessToken)
                credentials.options["drive_id"] = drive.driveID
                credentials.options["drive_type"] = drive.driveType
            } catch {
                let message = L10n.f("Failed to get OneDrive drive ID: %@ Try reconnecting the account.", error.localizedDescription)
                errorMessage = message
                stage = .failure(message)
                return nil
            }
        }

        do {
            if let existingAccount {
                try await accountManager.reconnectAccount(existingAccount, credentials: credentials)
                obtainedCredentials = nil
                stage = .saved
                return existingAccount
            }

            let account = try accountManager.addCloudAccount(
                providerID: profile.providerID,
                displayName: name,
                credentials: credentials
            )
            obtainedCredentials = nil
            stage = .saved
            return account
        } catch {
            let message = error.localizedDescription
            errorMessage = message
            stage = .failure(message)
            return nil
        }
    }

    func resetToInput() {
        stage = .input
        oauth.reset()
    }
}
