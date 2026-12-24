import AppKit
import Foundation
import Sparkle

/// Тихий менеджер автообновлений поверх Sparkle 2:
/// - проверяет обновления в фоне без всплывающих окон;
/// - при наличии новой версии выставляет `hasAvailableUpdate` (синяя точка возле ⚙️);
/// - при запуске обновления пользователем в Настройках скачивает, проверяет EdDSA-подпись,
///   устанавливает и автоматически перезапускает приложение.
@MainActor
final class AppUpdater: NSObject, ObservableObject {
    struct AvailableUpdate: Equatable, Sendable {
        let displayVersion: String
        let buildVersion: String
        let contentLength: UInt64
        let releaseNotes: String?
        let infoURL: URL?
        let isInformationOnly: Bool
    }

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available(AvailableUpdate)
        case downloading(downloaded: UInt64, total: UInt64)
        case extracting(progress: Double)
        case installing
        case error(String)
    }

    static let backgroundCheckInterval: TimeInterval = 2 * 60 * 60
    static let wakeOrActivateMinInterval: TimeInterval = 30 * 60

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var isConfigured = false
    @Published var automaticallyChecksForUpdates = true {
        didSet {
            guard isConfigured else { return }
            if updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates {
                updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
            }
            syncBackgroundSchedule()
        }
    }

    private var updater: SPUUpdater!
    private var hasStarted = false
    private var pendingInstallReply: ((SPUUserUpdateChoice) -> Void)?
    private var activeCancellation: (() -> Void)?
    private var periodicCheckTask: Task<Void, Never>?
    private var delayedWakeCheckTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var activateObserver: NSObjectProtocol?
    private var lastBackgroundAttemptAt: Date?
    private var expectedBytes: UInt64 = 0
    private var downloadedBytes: UInt64 = 0
    private var userInitiatedCheck = false
    private var isInstallingRequested = false
    private var recheckAfterDismissal = false
    private var recheckInBackgroundAfterDismissal = false

    override init() {
        super.init()
        self.updater = SPUUpdater(
            hostBundle: Bundle.main,
            applicationBundle: Bundle.main,
            userDriver: self,
            delegate: self
        )
    }

    var currentVersionString: String {
        Self.publicVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")
    }

    /// Показываем ли ненавязчивую синюю точку возле кнопки «Настройки».
    var hasAvailableUpdate: Bool {
        if case .available = phase { return true }
        return false
    }

    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .extracting, .installing:
            return true
        default:
            return false
        }
    }

    /// Запускает планировщик Sparkle и тихую фоновую проверку (вызывается один раз при старте окна).
    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        let publicKey = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let feedURL = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !publicKey.isEmpty, !feedURL.isEmpty else {
            isConfigured = false
            return
        }

        do {
            try updater.start()
            isConfigured = true
            updater.updateCheckInterval = Self.backgroundCheckInterval
            automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
            lastCheckedAt = updater.lastUpdateCheckDate
            installLifecycleObserversIfNeeded()
            syncBackgroundSchedule(runInitialCheck: true)
        } catch {
            isConfigured = false
        }
    }

    static func shouldRunBackgroundCheck(
        now: Date,
        lastCheckedAt: Date?,
        lastAttemptAt: Date?,
        minInterval: TimeInterval
    ) -> Bool {
        let latest = [lastCheckedAt, lastAttemptAt].compactMap { $0 }.max()
        guard let latest else { return true }
        return now.timeIntervalSince(latest) >= minInterval
    }

    private func installLifecycleObserversIfNeeded() {
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleBackgroundCheckIfDue(
                        minInterval: Self.wakeOrActivateMinInterval,
                        delaySeconds: 3.0
                    )
                }
            }
        }
        if activateObserver == nil {
            activateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleBackgroundCheckIfDue(
                        minInterval: Self.wakeOrActivateMinInterval,
                        delaySeconds: 0
                    )
                }
            }
        }
    }

    private func syncBackgroundSchedule(runInitialCheck: Bool = false) {
        periodicCheckTask?.cancel()
        periodicCheckTask = nil
        delayedWakeCheckTask?.cancel()
        delayedWakeCheckTask = nil

        guard isConfigured, automaticallyChecksForUpdates else { return }

        if runInitialCheck {
            scheduleBackgroundCheckIfDue(minInterval: 0, delaySeconds: 2.5)
        }

        periodicCheckTask = Task { @MainActor [weak self] in
            let intervalNanos = UInt64(Self.backgroundCheckInterval * 1_000_000_000)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNanos)
                guard !Task.isCancelled, let self else { return }
                self.performBackgroundCheckNow(minInterval: Self.backgroundCheckInterval)
            }
        }
    }

    private func scheduleBackgroundCheckIfDue(minInterval: TimeInterval, delaySeconds: Double) {
        guard isConfigured, automaticallyChecksForUpdates, !isBusy, !isInstallingRequested else { return }
        guard Self.shouldRunBackgroundCheck(
            now: Date(),
            lastCheckedAt: lastCheckedAt,
            lastAttemptAt: lastBackgroundAttemptAt,
            minInterval: minInterval
        ) else {
            return
        }
        if delaySeconds <= 0 {
            performBackgroundCheckNow(minInterval: minInterval)
            return
        }
        delayedWakeCheckTask?.cancel()
        let delayNanos = UInt64(delaySeconds * 1_000_000_000)
        delayedWakeCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled, let self else { return }
            self.delayedWakeCheckTask = nil
            self.performBackgroundCheckNow(minInterval: minInterval)
        }
    }

    private func performBackgroundCheckNow(minInterval: TimeInterval) {
        guard isConfigured, automaticallyChecksForUpdates, !isBusy, !isInstallingRequested else { return }
        guard Self.shouldRunBackgroundCheck(
            now: Date(),
            lastCheckedAt: lastCheckedAt,
            lastAttemptAt: lastBackgroundAttemptAt,
            minInterval: minInterval
        ) else {
            return
        }
        lastBackgroundAttemptAt = Date()
        if case .available = phase, let reply = pendingInstallReply {
            pendingInstallReply = nil
            recheckInBackgroundAfterDismissal = true
            reply(.dismiss)
            return
        }
        guard !updater.sessionInProgress else { return }
        updater.checkForUpdatesInBackground()
    }

    /// Ручная проверка из раздела «Настройки».
    func checkForUpdatesManually() {
        guard isConfigured else {
            phase = .error(L10n.t("Updates are not configured in this build."))
            return
        }
        guard !isBusy else { return }
        if case .available = phase, let reply = pendingInstallReply {
            pendingInstallReply = nil
            recheckAfterDismissal = true
            phase = .checking
            reply(.dismiss)
            return
        }
        startManualCheck()
    }

    private func startManualCheck() {
        userInitiatedCheck = true
        phase = .checking
        updater.checkForUpdates()
    }

    /// Запускает скачивание, установку и автоматический перезапуск для найденного обновления.
    func installAvailableUpdate() {
        guard case .available(let info) = phase else { return }
        if info.isInformationOnly {
            if let url = info.infoURL {
                NSWorkspace.shared.open(url)
            }
            return
        }
        guard let reply = pendingInstallReply else {
            checkForUpdatesManually()
            return
        }
        pendingInstallReply = nil
        isInstallingRequested = true
        phase = .downloading(downloaded: 0, total: info.contentLength)
        reply(.install)
    }

    func cancelOngoingOperation() {
        recheckAfterDismissal = false
        recheckInBackgroundAfterDismissal = false
        activeCancellation?()
        activeCancellation = nil
        userInitiatedCheck = false
        isInstallingRequested = false
        phase = .idle
    }
}

// MARK: - SPUUpdaterDelegate

extension AppUpdater: SPUUpdaterDelegate {
    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        Task { @MainActor in
            self.lastCheckedAt = updater.lastUpdateCheckDate ?? Date()
            if self.recheckAfterDismissal {
                self.recheckAfterDismissal = false
                self.recheckInBackgroundAfterDismissal = false
                self.startManualCheck()
            } else if self.recheckInBackgroundAfterDismissal {
                self.recheckInBackgroundAfterDismissal = false
                if self.isConfigured && self.automaticallyChecksForUpdates && !self.updater.sessionInProgress {
                    self.updater.checkForUpdatesInBackground()
                }
            }
        }
    }
}

// MARK: - SPUUserDriver (полностью тихий, без системных попапов Sparkle)

extension AppUpdater: SPUUserDriver {
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        activeCancellation = cancellation
        phase = .checking
    }

    func showUpdateFound(
        with appcastItem: SUAppcastItem,
        state: SPUUserUpdateState,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        activeCancellation = nil
        userInitiatedCheck = false
        lastCheckedAt = Date()

        let notes = Self.plainTextNotes(from: appcastItem.itemDescription)
        let update = AvailableUpdate(
            displayVersion: Self.publicVersion(appcastItem.displayVersionString),
            buildVersion: appcastItem.versionString,
            contentLength: appcastItem.contentLength,
            releaseNotes: notes,
            infoURL: appcastItem.infoURL,
            isInformationOnly: appcastItem.isInformationOnlyUpdate
        )
        pendingInstallReply = reply
        phase = .available(update)
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        guard case .available(let current) = phase else { return }
        guard let raw = String(data: downloadData.data, encoding: .utf8),
              let cleaned = Self.plainTextNotes(from: raw) else {
            return
        }
        phase = .available(
            AvailableUpdate(
                displayVersion: current.displayVersion,
                buildVersion: current.buildVersion,
                contentLength: current.contentLength,
                releaseNotes: cleaned,
                infoURL: current.infoURL,
                isInformationOnly: current.isInformationOnly
            )
        )
    }

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {
        // Не мешаем пользователю, если заметки релиза недоступны.
    }

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        activeCancellation = nil
        lastCheckedAt = Date()
        if userInitiatedCheck {
            phase = .upToDate
        } else if !hasAvailableUpdate {
            phase = .idle
        }
        userInitiatedCheck = false
        isInstallingRequested = false
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        activeCancellation = nil
        let shouldReport = userInitiatedCheck || isInstallingRequested
        userInitiatedCheck = false
        isInstallingRequested = false
        if shouldReport {
            phase = .error(Self.friendlyErrorMessage(for: error))
        }
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        activeCancellation = cancellation
        expectedBytes = 0
        downloadedBytes = 0
        phase = .downloading(downloaded: 0, total: 0)
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedBytes = expectedContentLength
        phase = .downloading(downloaded: downloadedBytes, total: expectedBytes)
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        downloadedBytes += length
        phase = .downloading(downloaded: downloadedBytes, total: expectedBytes)
    }

    func showDownloadDidStartExtractingUpdate() {
        activeCancellation = nil
        phase = .extracting(progress: 0)
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        phase = .extracting(progress: min(1, max(0, progress)))
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // Пользователь уже нажал «Обновить и перезапустить» — завершаем установку автоматически.
        phase = .installing
        reply(.install)
    }

    func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool,
        retryTerminatingApplication: @escaping () -> Void
    ) {
        phase = .installing
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        isInstallingRequested = false
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        activeCancellation = nil
        pendingInstallReply = nil
        userInitiatedCheck = false
        isInstallingRequested = false
        guard !recheckAfterDismissal && !recheckInBackgroundAfterDismissal else { return }
        switch phase {
        case .upToDate, .error:
            break
        default:
            phase = .idle
        }
    }

    // MARK: - Helpers

    private static func publicVersion(_ version: String) -> String {
        version.replacingOccurrences(of: #"^([0-9]+\.[0-9]+)\.0$"#, with: "$1", options: .regularExpression)
    }

    private static func plainTextNotes(from htmlOrText: String?) -> String? {
        guard let htmlOrText, !htmlOrText.isEmpty else { return nil }
        let stripped = htmlOrText
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "</p>|</li>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<li[^>]*>", with: "• ", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? nil : stripped
    }

    private static func friendlyErrorMessage(for error: any Error) -> String {
        var current: NSError? = error as NSError
        for _ in 0..<8 {
            guard let nsError = current else { break }
            if nsError.domain == NSURLErrorDomain {
                switch nsError.code {
                case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                    return L10n.t("Could not check for updates: the internet connection is unavailable.")
                case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorCannotConnectToHost:
                    return L10n.t("Could not connect to the update server. Check your network and DNS settings.")
                case NSURLErrorTimedOut:
                    return L10n.t("The connection to the update server timed out.")
                case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
                     NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                     NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
                     NSURLErrorClientCertificateRequired:
                    return L10n.t("Could not establish a secure connection to the update server. Check its TLS certificate.")
                default:
                    return L10n.f("Could not connect to the update server: %@", nsError.localizedDescription)
                }
            }
            if nsError.domain == "SUSparkleErrorDomain" {
                // SPUDownloader puts the HTTP status at the end of its description, not in the error code.
                let description = nsError.localizedDescription
                if description.contains("A network error occurred while downloading "),
                   let range = description.range(of: #"\(([1-5][0-9]{2})\)$"#, options: .regularExpression),
                   let status = Int(description[range].dropFirst().dropLast()) {
                    if status == 404 {
                        return L10n.t("The update server returned HTTP 404. The appcast may be missing or the release repository may be private.")
                    }
                    return L10n.f("The update server returned HTTP %ld.", status)
                }
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return (error as NSError).localizedDescription
    }
}
