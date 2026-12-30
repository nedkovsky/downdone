import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import Network

// Keep progress sampling off the main actor so fast transfers do not enqueue UI work for every chunk.
private actor LANProgressThrottle {
    private let clock = ContinuousClock()
    private var last: ContinuousClock.Instant?

    func shouldReport(bytes: UInt64, total: UInt64) -> Bool {
        let now = clock.now
        if bytes != total, let last, last.duration(to: now) < .milliseconds(150) { return false }
        last = now
        return true
    }
}

struct LANPeer: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let os: String
    let supportsNotes: Bool
    let notesRevision: String?
    fileprivate let endpoint: NWEndpoint
}

struct LANIncomingRequest: Identifiable, Sendable {
    let id: UUID
    let offer: LANOffer
    let code: String
    let expiresAt: Date
}

struct LANTransferItem: Identifiable, Sendable {
    enum State: Sendable {
        case preparing, waiting, transferring, completed, declined, cancelled, failed, interrupted
    }

    let id: UUID
    var name: String
    let peerName: String
    let isIncoming: Bool
    var isMobile = false
    var isFTP = false
    var state: State
    var code: String?
    var requiresCodeConfirmation = false
    var bytes: UInt64 = 0
    var totalBytes: UInt64 = 0
    var bytesPerSecond: Double = 0
    var error: String?
    var deliveredURL: URL?
}

@MainActor
final class LANShareManager: ObservableObject {
    private static let serviceType = "_downdone._tcp"
    private static let serviceDomain = "local."
    private static let idKey = "DownDone.lan.deviceID"
    private static let nameKey = "DownDone.lan.deviceName"
    private static let receivingKey = "DownDone.lan.receivingEnabled"
    private static let signingKey = "DownDone.lan.signingKey"
    private static let trustedSendersKey = "DownDone.lan.trustedSenders"
    private static let connectionTimeout: Duration = .seconds(20)
    private static let peerDecisionTimeout: Duration = .seconds(75)

    @Published private(set) var receivingEnabled: Bool
    @Published private(set) var deviceName: String
    @Published private(set) var peers: [LANPeer] = []
    @Published private(set) var incoming: LANIncomingRequest?
    @Published private(set) var completedIncoming: LANTransferItem?
    @Published private(set) var trustedSenders: [String: URL]
    @Published private(set) var transfers: [LANTransferItem] = []
    @Published private(set) var discoveryError: String?
    @Published private(set) var diagnostics: [String] = []

    // Keep raw endpoint, TXT and error descriptions out of the copyable report.
    private func diagnose(_ event: String) {
        let time = Date().ISO8601Format().suffix(9)
        diagnostics = Array(diagnostics.suffix(39)) + ["\(time) \(event)"]
    }

    private enum NotesRouteError: Error { case outsideSubnet }

    private func diagnosticCode(_ error: Error) -> String {
        if error is NotesRouteError { return "rejected subnet" }
        if let lan = error as? LANError { return String(describing: lan) }
        let ns = error as NSError
        return "\(type(of: error)) #\(ns.code)"
    }

    @Published private(set) var mobile = MobileShareState()
    @Published private(set) var ftp = FTPShareState()
    @Published private(set) var notes: [LANNote] = []

    var hasConnectedLANDevices: Bool {
        peers.contains(where: \.supportsNotes) || mobile.peerName != nil
    }

    var onAccepted: (@MainActor (UUID, LANOffer, URL) -> Void)?
    var onProgress: (@MainActor (UUID, DownloadEngineProgress) -> Void)?
    var onFinished: (@MainActor (UUID, Result<URL, Error>) -> Void)?

    var activeTransfersCount: Int {
        transfers.filter {
            switch $0.state {
            case .preparing, .waiting, .transferring: true
            case .completed, .declined, .cancelled, .failed, .interrupted: false
            }
        }.count
    }

    var acceptedWaitingTransfers: [LANTransferItem] {
        transfers.filter { $0.state == .waiting && operations[$0.id]?.accepted == true }
    }

    private let defaults: UserDefaults
    private let deviceID: String
    private let signingKey: Curve25519.Signing.PrivateKey
    private let clock = ContinuousClock()
    private let sleepPreventer = SleepPreventer()
    private var shareVisible = false
    private var trayPhoneSharing = false
    private var browsingFromHome = false
    private var stopped = false
    private var browser: NWBrowser?
    private var browserID: UUID?
    private var listener: NWListener?
    private var listenerID: UUID?
    private var browserError: String?
    private var listenerError: String?
    private var actionError: String?
    private var operations: [UUID: Operation] = [:]
    private var outgoingResumes: [String: OutgoingResumeRecord] = [:]
    private var incomingResumes: [String: IncomingResumeRecord] = [:]
    private var resumeOperationRows: [UUID: UUID] = [:]
    private var resumeRowSamples: [UUID: (instant: ContinuousClock.Instant, bytes: UInt64)] = [:]
    private var incomingConnectionAttempts = AttemptLimiter<Data>(limit: 24)
    private var addressAttempts = AttemptLimiter<Data>(limit: 4)
    private var deviceAttempts = AttemptLimiter<String>(limit: 4)
    private let notesStore: LANNotesStore
    private var notesState: LANNotesState
    private var notesSyncTasks: [String: Task<Void, Never>] = [:]
    private var lastSyncedNotesKey: [String: String] = [:]
    private lazy var mobileServer = MobileShareServer(owner: self)
    private lazy var ftpServer = FTPShareServer(owner: self)

    private struct OutgoingResumeRecord {
        let rowID: UUID
        let state: LANSenderResumeState
        let peer: LANPeer
        let cleanupURL: URL?
    }

    private struct IncomingResumeRecord {
        let rowID: UUID
        let state: LANReceiverResumeState
        let peer: LANPeer?
    }

    @MainActor private final class Operation {
        let isIncoming: Bool
        let address: Data?
        let isMobile: Bool
        var peerID: String?
        var accepted = false
        var peerSupportsResume = false
        var isTransferring = false
        var connection: LANConnection?
        var task: Task<Void, Never>?
        var timeout: Task<Void, Never>?
        var confirmation: CheckedContinuation<Bool, Error>?
        var approval: CheckedContinuation<URL?, Error>?
        var waitingError: NWError?
        var interruption: Error?
        var progressSample: (instant: ContinuousClock.Instant, bytes: UInt64)?

        init(isIncoming: Bool, address: Data? = nil, peerID: String? = nil, isMobile: Bool = false) {
            self.isIncoming = isIncoming
            self.address = address
            self.peerID = peerID
            self.isMobile = isMobile
        }
    }

    struct AttemptLimiter<Key: Hashable> {
        let limit: Int
        private var recent: [Key: [ContinuousClock.Instant]] = [:]

        init(limit: Int = 4) {
            self.limit = limit
        }

        mutating func admit(_ key: Key, now: ContinuousClock.Instant) -> Bool {
            let cutoff = now.advanced(by: .seconds(-60))
            recent = recent.compactMapValues { timestamps in
                let remaining = timestamps.filter { $0 > cutoff }
                return remaining.isEmpty ? nil : remaining
            }
            let attempts = recent[key] ?? []
            guard attempts.count < limit, recent[key] != nil || recent.count < 128 else { return false }
            recent[key] = attempts + [now]
            return true
        }

        mutating func reset(_ key: Key) { recent.removeValue(forKey: key) }
    }

    init(defaults: UserDefaults = .standard, notesStore: LANNotesStore = LANNotesStore()) {
        self.defaults = defaults
        self.notesStore = notesStore
        let loadedNotes = notesStore.load()
        self.notesState = loadedNotes
        self.notes = loadedNotes.notes
        trustedSenders = (defaults.dictionary(forKey: Self.trustedSendersKey) as? [String: String] ?? [:])
            .mapValues { URL(fileURLWithPath: $0, isDirectory: true) }
        if let stored = defaults.data(forKey: Self.signingKey),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: stored) {
            signingKey = key
        } else {
            signingKey = Curve25519.Signing.PrivateKey()
            defaults.set(signingKey.rawRepresentation, forKey: Self.signingKey)
        }
        if let value = defaults.string(forKey: Self.idKey), let id = UUID(uuidString: value) {
            deviceID = id.uuidString.lowercased()
        } else {
            deviceID = UUID().uuidString.lowercased()
            defaults.set(deviceID, forKey: Self.idKey)
        }
        deviceName = defaults.string(forKey: Self.nameKey).flatMap(Self.validName)
            ?? Host.current().localizedName.flatMap(Self.validName)
            ?? L10n.t("This device")
        receivingEnabled = defaults.bool(forKey: Self.receivingKey)
    }

    func start() {
        refreshDiscovery()
    }

    func setSharingVisible(_ visible: Bool, browsingFromHome: Bool = false) {
        shareVisible = visible
        self.browsingFromHome = browsingFromHome
        if !visible {
            setActionError(nil)
            if !trayPhoneSharing { mobileServer.stopPairing() }
        }
        refreshDiscovery()
    }

    func setReceivingEnabled(_ enabled: Bool) {
        receivingEnabled = enabled
        defaults.set(enabled, forKey: Self.receivingKey)
        setActionError(nil)
        if !enabled {
            stopListener()
            for (id, operation) in operations where operation.isIncoming && operation.address != nil {
                interrupt(id, with: CancellationError())
            }
        }
        refreshDiscovery()
    }

    func setDeviceName(_ rawName: String) {
        guard let name = Self.validName(rawName) else {
            setActionError(L10n.t("Enter a shorter device name without control characters."))
            return
        }
        setActionError(nil)
        guard name != deviceName else { return }
        deviceName = name
        defaults.set(name, forKey: Self.nameKey)
        if let listener { listener.service = advertisedService }
        refreshDiscovery()
    }

    func shutdown() {
        stopped = true
        for task in notesSyncTasks.values { task.cancel() }
        notesSyncTasks.removeAll()
        lastSyncedNotesKey.removeAll()
        mobileServer.stop()
        ftpServer.stop()
        stopBrowser()
        stopListener()
        for id in Array(operations.keys) {
            interrupt(id, with: CancellationError())
        }
        sleepPreventer.release()
    }

    @discardableResult
    func addNote(_ text: String) throws -> LANNote {
        let note = try notesState.add(text: text, authorDeviceID: deviceID, authorName: deviceName)
        persistAndBroadcastNotes()
        return note
    }

    @discardableResult
    func deleteNote(id: String) -> Bool {
        let changed = notesState.delete(id: id)
        if changed {
            persistAndBroadcastNotes()
        }
        return changed
    }

    @discardableResult
    func addMobileNote(_ text: String, authorName: String) throws -> LANNote {
        let note = try notesState.add(text: text, authorDeviceID: "mobile", authorName: authorName)
        persistAndBroadcastNotes()
        return note
    }

    @discardableResult
    func deleteMobileNote(id: String) -> Bool {
        let changed = notesState.delete(id: id)
        if changed {
            persistAndBroadcastNotes()
        }
        return changed
    }

    private func persistAndBroadcastNotes(excludePeerID: String? = nil) {
        notesStore.save(notesState)
        if notes != notesState.notes {
            notes = notesState.notes
        }
        if let listener {
            listener.service = advertisedService
        }
        syncNotesWithAllPeers(force: true, excludePeerID: excludePeerID)
    }

    func send(_ urls: [URL], to peer: LANPeer) {
        beginOutgoing(urls: urls, to: peer, cleanupURL: nil)
    }

    /// Builds a ZIP in a private temp directory and sends it as a single file.
    func sendAsZip(_ urls: [URL], to peer: LANPeer) {
        guard !urls.isEmpty, !stopped,
              let currentPeer = peers.first(where: { $0.id == peer.id }) else { return }
        guard operations.values.filter({ !$0.isIncoming }).count < 2,
              !operations.values.contains(where: { !$0.isIncoming && $0.peerID == peer.id }) else {
            setActionError(L10n.t("Too many local transfers are active."))
            return
        }
        setActionError(nil)
        let id = UUID()
        let operation = Operation(isIncoming: false, peerID: peer.id)
        operations[id] = operation
        let name = Self.zipName(for: urls)
        insertTransfer(LANTransferItem(
            id: id, name: name, peerName: currentPeer.name, isIncoming: false, state: .preparing
        ))
        let identity = LANIdentity(id: deviceID, name: deviceName, os: "macos", signingKey: signingKey)
        operation.task = Task { [weak self] in
            guard let self else { return }
            do {
                let archive = try await Self.makeZip(urls: urls, name: name)
                do {
                    try Task.checkCancellation()
                    await self.performOutgoing(
                        id: id, operation: operation, urls: [archive.url],
                        peer: currentPeer, identity: identity, cleanupURL: archive.directory
                    )
                } catch {
                    // Cancellation between a finished ZIP and resume-record
                    // registration still owns the temporary directory.
                    if outgoingResumes[id.uuidString] == nil {
                        Self.removeCleanup(archive.directory)
                    }
                    throw error
                }
            } catch {
                self.finish(id, deliveredURL: nil, error: error)
            }
        }
    }

    private func beginOutgoing(urls: [URL], to peer: LANPeer, cleanupURL: URL?) {
        guard !stopped, !urls.isEmpty, let currentPeer = peers.first(where: { $0.id == peer.id }) else { return }
        guard operations.values.filter({ !$0.isIncoming }).count < 2,
              !operations.values.contains(where: { !$0.isIncoming && $0.peerID == peer.id }) else {
            setActionError(L10n.t("Too many local transfers are active."))
            return
        }
        setActionError(nil)
        let id = UUID()
        let operation = Operation(isIncoming: false, peerID: peer.id)
        operations[id] = operation
        let initialName = urls.count == 1 ? urls[0].lastPathComponent : L10n.t("Local transfer")
        insertTransfer(LANTransferItem(
            id: id, name: initialName, peerName: currentPeer.name, isIncoming: false, state: .preparing
        ))
        let identity = LANIdentity(id: deviceID, name: deviceName, os: "macos", signingKey: signingKey)
        operation.task = Task { [weak self] in
            guard let self else { return }
            await self.performOutgoing(
                id: id, operation: operation, urls: urls,
                peer: currentPeer, identity: identity, cleanupURL: cleanupURL
            )
        }
    }

    private func performOutgoing(
        id: UUID, operation: Operation, urls: [URL], peer: LANPeer,
        identity: LANIdentity, cleanupURL: URL?
    ) async {
        let progressThrottle = LANProgressThrottle()
        let transferID = id.uuidString
        let preparation = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try P2PFileManifestBuilder.buildForLAN(from: urls)
        }
        do {
            let prepared = try await withTaskCancellationHandler {
                try await preparation.value
            } onCancel: {
                preparation.cancel()
            }
            try Task.checkCancellation()
            updateTransfer(id) {
                $0.name = prepared.manifest.shareName
                $0.totalBytes = prepared.manifest.totalSize
            }
            outgoingResumes[transferID] = OutgoingResumeRecord(
                rowID: id,
                state: LANSenderResumeState(
                    transferID: transferID,
                    manifestHash: LANTransfer.manifestHash(prepared.manifest),
                    peerID: peer.id,
                    prepared: prepared,
                    identity: identity
                ),
                peer: peer,
                cleanupURL: cleanupURL
            )
            armTimeout(id, after: Self.connectionTimeout)
            let socket = try await connect(to: peer.endpoint, operation: operation)
            let peerSupportsResume = try await LANTransfer.send(
                over: socket, prepared: prepared, identity: identity,
                confirmation: { [weak self] _ in
                    guard let self else { throw CancellationError() }
                    try Task.checkCancellation()
                    await self.updateTransfer(id) { $0.state = .waiting }
                    await self.armTimeout(id, after: Self.peerDecisionTimeout)
                    return true
                },
                progress: { [weak self] bytes, total in
                    if await progressThrottle.shouldReport(bytes: bytes, total: total) {
                        await self?.recordProgress(id, bytes: bytes, total: total)
                    }
                },
                transferID: transferID,
                supportsResume: true,
                onResumeSupport: { [weak self] supported in
                    await self?.markResumeSupport(id, supported: supported)
                }
            )
            operation.peerSupportsResume = peerSupportsResume
            discardOutgoingRecords(rowID: id)
            finish(id, deliveredURL: nil, error: nil)
        } catch {
            let registered = outgoingResumes[transferID] != nil
            if !registered {
                Self.removeCleanup(cleanupURL)
            }
            if registered, operation.peerSupportsResume, Self.isResumable(error) {
                markInterrupted(id)
            } else {
                discardOutgoingRecords(rowID: id)
                finish(id, deliveredURL: nil, error: error)
            }
        }
    }

    private static func removeCleanup(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func discardOutgoingRecords(rowID: UUID) {
        let matches = outgoingResumes.filter { $0.value.rowID == rowID }
        for record in matches.values { Self.removeCleanup(record.cleanupURL) }
        outgoingResumes = outgoingResumes.filter { $0.value.rowID != rowID }
    }

    private func markResumeSupport(_ id: UUID, supported: Bool) {
        operations[id]?.peerSupportsResume = supported
    }

    private nonisolated static func isResumable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        guard let lan = error as? LANError else { return false }
        switch lan {
        case .disconnected, .timedOut: return true
        default: return false
        }
    }

    private func markInterrupted(_ id: UUID) {
        guard let operation = operations.removeValue(forKey: id) else { return }
        operation.timeout?.cancel()
        operation.connection?.close()
        resumePendingDecisions(id, operation: operation, error: LANError.disconnected)
        updateSleepAssertion()
        updateTransfer(id) {
            $0.state = .interrupted
            $0.code = nil
            $0.requiresCodeConfirmation = false
            $0.bytesPerSecond = 0
            $0.error = nil
        }
    }

    private static func zipName(for urls: [URL]) -> String {
        let base = urls.count == 1 ? urls[0].lastPathComponent : L10n.t("Local transfer")
        let name = base.lowercased().hasSuffix(".zip") ? base : base + ".zip"
        return (try? P2PPathPolicy.validateShareName(name)) ?? "Local transfer.zip"
    }

    private static func makeZip(urls: [URL], name: String) async throws -> (url: URL, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownDone-zip-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let archive = directory.appendingPathComponent(name, isDirectory: false)

            guard let ancestor = commonAncestor(of: urls) else {
                throw P2PShareError.ioError(L10n.t("Could not prepare the ZIP archive."))
            }
            let ancestorPrefix = ancestor.path.hasSuffix("/") ? ancestor.path : ancestor.path + "/"
            var relatives: [String] = []
            for url in urls {
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(ancestorPrefix) else {
                    throw P2PShareError.ioError(L10n.t("Could not prepare the ZIP archive."))
                }
                let relative = String(path.dropFirst(ancestorPrefix.count))
                guard !relative.isEmpty, !relative.split(separator: "/").contains("..") else {
                    throw P2PShareError.ioError(L10n.t("Could not prepare the ZIP archive."))
                }
                relatives.append(relative)
            }

            let total = totalSize(of: urls)
            if let capacity = try? directory.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]
            ).volumeAvailableCapacityForImportantUsage,
               total > UInt64(capacity) {
                throw P2PShareError.ioError(L10n.t("There is not enough free space for this transfer."))
            }

            let result = try await ProcessRunner.shared.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/zip"),
                arguments: ["-r", "-0", "-y", "-q", archive.path] + relatives,
                timeout: 24 * 60 * 60,
                environment: nil,
                outputLimit: 64 * 1_024,
                terminateProcessTree: true,
                currentDirectoryURL: ancestor
            )
            guard result.exitCode == 0, !result.timedOut,
                  let size = try? archive.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0 else {
                throw P2PShareError.ioError(L10n.t("Could not prepare the ZIP archive."))
            }
            return (archive, directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func commonAncestor(of urls: [URL]) -> URL? {
        let directories = urls.map { $0.deletingLastPathComponent().standardizedFileURL.pathComponents }
        guard var prefix = directories.first else { return nil }
        for components in directories.dropFirst() {
            var count = 0
            while count < prefix.count, count < components.count, prefix[count] == components[count] {
                count += 1
            }
            prefix = Array(prefix.prefix(count))
        }
        guard !prefix.isEmpty else { return nil }
        return URL(fileURLWithPath: NSString.path(withComponents: prefix), isDirectory: true)
    }

    private static func totalSize(of urls: [URL]) -> UInt64 {
        var total: UInt64 = 0
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        for url in urls {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                let enumerator = FileManager.default.enumerator(
                    at: url, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants]
                )
                while let child = enumerator?.nextObject() as? URL {
                    let childValues = try? child.resourceValues(forKeys: Set(keys))
                    if childValues?.isRegularFile == true {
                        total += UInt64(max(0, childValues?.fileSize ?? 0))
                    }
                }
            } else {
                total += UInt64(max(0, values?.fileSize ?? 0))
            }
        }
        return total
    }

    func confirm(_ id: UUID, code: String) -> Bool {
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }),
              let operation = operations[id], let confirmation = operation.confirmation,
              let expectedCode = transfers.first(where: { $0.id == id })?.code else { return false }
        operation.confirmation = nil
        let matches = code == expectedCode
        updateTransfer(id) { $0.requiresCodeConfirmation = false }
        armTimeout(id, after: Self.peerDecisionTimeout)
        confirmation.resume(returning: matches)
        return matches
    }

    func dismissCompletedIncoming(_ id: UUID) {
        if completedIncoming?.id == id { completedIncoming = nil }
    }

    func forgetTrustedSenders() {
        trustedSenders.removeAll()
        defaults.removeObject(forKey: Self.trustedSendersKey)
    }

    func accept(_ id: UUID, destination: URL, remember: Bool = false) {
        guard destination.isFileURL, let request = incoming, request.id == id,
              let operation = operations[id] else { return }
        if operation.isMobile {
            operation.accepted = true
            incoming = nil
            onAccepted?(id, request.offer, destination)
            mobileServer.approve(id, at: destination, remember: remember)
            return
        }
        guard let approval = operation.approval else { return }
        if remember, let key = request.offer.deviceKey {
            trustedSenders[key.base64EncodedString()] = destination
            defaults.set(trustedSenders.mapValues(\.path), forKey: Self.trustedSendersKey)
        }
        operation.approval = nil
        operation.accepted = true
        incoming = nil
        armTimeout(id, after: Self.peerDecisionTimeout)
        onAccepted?(id, request.offer, destination)
        approval.resume(returning: destination)
    }

    func decline(_ id: UUID) {
        if operations[id]?.isMobile == true {
            mobileServer.decline(id)
            return
        }
        guard incoming?.id == id, let operation = operations[id], let approval = operation.approval else { return }
        operation.approval = nil
        incoming = nil
        armTimeout(id, after: Self.connectionTimeout)
        approval.resume(returning: nil)
    }

    func cancel(_ id: UUID) {
        if operations[id]?.isMobile == true {
            mobileServer.cancel(id)
            return
        }
        interrupt(id, with: CancellationError())
    }

    func cancelAndWait(_ id: UUID) async {
        let task = operations[id]?.task
        cancel(id)
        await task?.value
    }

    func remove(_ id: UUID) {
        guard operations[id] == nil else { return }
        discardOutgoingRecords(rowID: id)
        incomingResumes = incomingResumes.filter { $0.value.rowID != id }
        resumeRowSamples.removeValue(forKey: id)
        transfers.removeAll { $0.id == id }
    }

    func isResumeTransfer(_ id: UUID) -> Bool {
        outgoingResumes.values.contains { $0.rowID == id } ||
            incomingResumes.values.contains { $0.rowID == id }
    }

    func resume(_ id: UUID) {
        if let record = outgoingResumes.values.first(where: { $0.rowID == id }) {
            resumeOutgoing(record)
        } else if let record = incomingResumes.values.first(where: { $0.rowID == id }) {
            resumeIncoming(record)
        }
    }

    private func resumeOutgoing(_ record: OutgoingResumeRecord) {
        guard !stopped, operations[record.rowID] == nil else { return }
        let peer = peers.first { $0.id == record.state.peerID } ?? record.peer
        let operation = Operation(isIncoming: false, peerID: record.state.peerID)
        operation.peerSupportsResume = true
        operations[record.rowID] = operation
        setActionError(nil)
        updateTransfer(record.rowID) {
            $0.state = .waiting
            $0.error = nil
            $0.bytesPerSecond = 0
        }
        let progressThrottle = LANProgressThrottle()
        operation.task = Task { [weak self] in
            guard let self else { return }
            do {
                self.armTimeout(record.rowID, after: Self.connectionTimeout)
                let socket = try await self.connect(to: peer.endpoint, operation: operation)
                try await LANTransfer.resumeSend(
                    over: socket, state: record.state,
                    progress: { [weak self] bytes, total in
                        if await progressThrottle.shouldReport(bytes: bytes, total: total) {
                            await self?.recordProgress(record.rowID, bytes: bytes, total: total)
                        }
                    }
                )
                self.discardOutgoingRecords(rowID: record.rowID)
                self.finish(record.rowID, deliveredURL: nil, error: nil)
            } catch {
                if Self.isResumable(error) {
                    self.markInterrupted(record.rowID)
                } else {
                    self.discardOutgoingRecords(rowID: record.rowID)
                    self.finish(record.rowID, deliveredURL: nil, error: error)
                }
            }
        }
    }

    private func resumeIncoming(_ record: IncomingResumeRecord) {
        guard !stopped, operations[record.rowID] == nil else { return }
        guard let peer = peers.first(where: { $0.id == record.state.senderID }) ?? record.peer else {
            setActionError(L10n.t("Local network discovery is unavailable."))
            return
        }
        let operation = Operation(isIncoming: true, peerID: record.state.senderID)
        operation.peerSupportsResume = true
        operations[record.rowID] = operation
        setActionError(nil)
        updateTransfer(record.rowID) {
            $0.state = .waiting
            $0.error = nil
            $0.bytesPerSecond = 0
        }
        let progressThrottle = LANProgressThrottle()
        operation.task = Task { [weak self] in
            guard let self else { return }
            do {
                self.armTimeout(record.rowID, after: Self.connectionTimeout)
                let socket = try await self.connect(to: peer.endpoint, operation: operation)
                let delivered = try await LANTransfer.resumeReceive(
                    over: socket, state: record.state,
                    progress: { [weak self] bytes, total in
                        if await progressThrottle.shouldReport(bytes: bytes, total: total) {
                            await self?.recordProgress(record.rowID, bytes: bytes, total: total)
                        }
                    }
                )
                self.completeResumeOperation(record.rowID, rowID: record.rowID,
                                             deliveredURL: delivered, sent: false)
            } catch let interrupted as LANTransferInterrupted {
                self.incomingResumes.removeValue(forKey: record.state.transferID)
                self.incomingResumes[interrupted.state.transferID] = IncomingResumeRecord(
                    rowID: record.rowID, state: interrupted.state,
                    peer: self.peers.first { $0.id == interrupted.state.senderID } ?? record.peer
                )
                self.markInterrupted(record.rowID)
            } catch {
                if Self.isResumable(error) {
                    self.markInterrupted(record.rowID)
                } else {
                    self.incomingResumes.removeValue(forKey: record.state.transferID)
                    self.finish(record.rowID, deliveredURL: nil, error: error)
                }
            }
        }
    }

    func startMobileSharing(fromTray: Bool = false) {
        guard !stopped, shareVisible || fromTray else { return }
        if fromTray { trayPhoneSharing = true }
        mobileServer.start()
    }

    func closeTrayPhoneSharing() {
        trayPhoneSharing = false
        mobileServer.stop()
    }

    func stopMobileSharing() { mobileServer.stop() }

    func sendToMobile(_ urls: [URL]) { mobileServer.send(urls) }

    func updateMobileState(_ state: MobileShareState) { mobile = state }

    func startFTPSharing(at destination: URL) {
        guard !stopped, shareVisible else { return }
        ftpServer.start(destination: destination)
    }

    func stopFTPSharing() { ftpServer.stop() }

    func changeFTPPassword(_ password: String) throws { try ftpServer.setPassword(password) }

    func changeFTPDestination(_ destination: URL) throws { try ftpServer.setDestination(destination) }

    func updateFTPState(_ state: FTPShareState) { ftp = state }

    func beginFTPReceive(_ id: UUID, name: String, at destination: URL, task: Task<Void, Never>) -> Bool {
        guard !stopped, !Task.isCancelled else { return false }
        let peerName = "FTP"
        let offer = LANOffer(senderID: id.uuidString, senderName: peerName, os: "ftp",
                             shareName: name, fileCount: 1, totalBytes: 0,
                             preview: [name], isMultiFile: false)
        let operation = Operation(isIncoming: true)
        operation.accepted = true
        operation.task = task
        operations[id] = operation
        insertTransfer(LANTransferItem(id: id, name: name, peerName: peerName, isIncoming: true,
                                       isFTP: true, state: .preparing))
        onAccepted?(id, offer, destination)
        return true
    }

    func beginMobileReceive(_ id: UUID, name: String, size: UInt64, peerName: String, autoDestination: URL?) -> Bool {
        guard !stopped, autoDestination != nil || incoming == nil else { return false }
        let offer = LANOffer(senderID: id.uuidString, senderName: peerName, os: "mobile",
                             shareName: name, fileCount: 1, totalBytes: size,
                             preview: [name], isMultiFile: false)
        let operation = Operation(isIncoming: true, isMobile: true)
        operations[id] = operation
        insertTransfer(LANTransferItem(id: id, name: name, peerName: peerName, isIncoming: true,
                                       isMobile: true, state: .waiting, totalBytes: size))
        if let autoDestination {
            operation.accepted = true
            onAccepted?(id, offer, autoDestination)
        } else {
            incoming = LANIncomingRequest(id: id, offer: offer, code: "",
                                          expiresAt: Date().addingTimeInterval(TimeInterval(LANTransfer.approvalSeconds)))
            if !trayPhoneSharing { showIncomingRequest() }
        }
        return true
    }

    func attachMobileUpload(_ id: UUID, task: Task<Void, Never>) { operations[id]?.task = task }

    func progressIncomingReceive(_ id: UUID, bytes: UInt64, total: UInt64) {
        recordProgress(id, bytes: bytes, total: total)
    }

    func finishIncomingReceive(_ id: UUID, result: Result<URL, Error>) {
        switch result {
        case .success(let url): finish(id, deliveredURL: url, error: nil)
        case .failure(let error): finish(id, deliveredURL: nil, error: error)
        }
    }

    private static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.preferNoProxies = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    private func connect(to endpoint: NWEndpoint, operation: Operation) async throws -> LANConnection {
        try Task.checkCancellation()
        let rawConnection = NWConnection(to: endpoint, using: Self.tcpParameters())
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var didResume = false
            let finish: @MainActor (Result<Void, Error>) -> Void = { result in
                guard !didResume else { return }
                didResume = true
                rawConnection.stateUpdateHandler = nil
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
            rawConnection.stateUpdateHandler = { state in
                Task { @MainActor in
                    switch state {
                    case .ready:
                        operation.waitingError = nil
                        if Self.isSameSubnet(rawConnection.currentPath) {
                            finish(.success(()))
                        } else {
                            finish(.failure(LANError.disconnected))
                        }
                    case .waiting(let error):
                        operation.waitingError = error
                        if Self.isPrivacyDenied(error) {
                            finish(.failure(LANConnectionDiagnostic.privacyDenied))
                        }
                    case .failed(let error):
                        operation.waitingError = nil
                        finish(.failure(error))
                    case .cancelled:
                        finish(.failure(LANError.disconnected))
                    case .setup, .preparing:
                        operation.waitingError = nil
                    default:
                        break
                    }
                }
            }
            operation.connection = LANConnection(rawConnection)
        }
        try Task.checkCancellation()
        guard let connection = operation.connection else { throw LANError.disconnected }
        return connection
    }

    private enum LANConnectionDiagnostic: LocalizedError {
        case privacyDenied
        case waitingTimeout(String)

        var errorDescription: String? {
            switch self {
            case .privacyDenied:
                return L10n.t("Local Network access was denied. Allow DownDone in System Settings > Privacy & Security > Local Network.")
            case .waitingTimeout(let reason):
                return "\(L10n.t("The local connection timed out while waiting:")) \(reason)"
            }
        }
    }

    private nonisolated static func isPrivacyDenied(_ error: NWError) -> Bool {
        switch error {
        case .posix(let code): return code == .EPERM
        case .dns(let code): return code == -65570 // kDNSServiceErr_PolicyDenied
        default: return false
        }
    }

    // A TXT/SRV record can be forged. Check the actual route before sending an offer.
    private nonisolated static func isSameSubnet(_ path: NWPath?) -> Bool {
        guard let path, let localEndpoint = path.localEndpoint, let remoteEndpoint = path.remoteEndpoint,
              let local = sourceAddress(localEndpoint), let remote = sourceAddress(remoteEndpoint),
              local.count == remote.count else { return false }
        let interfaces = Set(path.availableInterfaces.map(\.name))
        let family = local.count == 4 ? AF_INET : AF_INET6
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let addresses else { return false }
        defer { freeifaddrs(addresses) }
        for entry in sequence(first: addresses, next: { $0.pointee.ifa_next }) {
            let interface = entry.pointee
            guard interface.ifa_flags & UInt32(IFF_UP) != 0,
                  interface.ifa_flags & UInt32(IFF_POINTOPOINT | IFF_LOOPBACK) == 0,
                  let name = interface.ifa_name,
                  interfaces.isEmpty || interfaces.contains(String(cString: name)),
                  let address = interface.ifa_addr, Int32(address.pointee.sa_family) == family,
                  let mask = interface.ifa_netmask,
                  ipBytes(address, family: family) == local else { continue }
            if sameLANSubnet(local: local, remote: remote, mask: ipBytes(mask, family: family)) { return true }
        }
        return false
    }

    nonisolated static func sameLANSubnet(local: Data, remote: Data, mask: Data) -> Bool {
        guard local.count == remote.count, local.count == mask.count,
              local.count == 4 || local.count == 16 else { return false }
        func localRange(_ ip: Data) -> Bool {
            if ip.count == 4 {
                return ip[0] == 10 || (ip[0] == 172 && (16...31).contains(ip[1])) ||
                    (ip[0] == 192 && ip[1] == 168) || (ip[0] == 169 && ip[1] == 254)
            }
            return ip[0] & 0xfe == 0xfc || (ip[0] == 0xfe && ip[1] & 0xc0 == 0x80)
        }
        guard localRange(local), localRange(remote) else { return false }
        // Link-local addresses are on-link even when Darwin reports a host netmask.
        if local.count == 4, local[0] == 169, local[1] == 254, remote[0] == 169, remote[1] == 254 { return true }
        if local.count == 16, local[0] == 0xfe, local[1] & 0xc0 == 0x80,
           remote[0] == 0xfe, remote[1] & 0xc0 == 0x80 { return true }
        return mask.contains(where: { $0 != 0 }) &&
            zip(zip(local, remote), mask).allSatisfy { pair, byte in (pair.0 ^ pair.1) & byte == 0 }
    }

    nonisolated static func ipBytes(_ address: UnsafePointer<sockaddr>, family: Int32) -> Data {
        let offset = family == AF_INET ? (MemoryLayout<sockaddr_in>.offset(of: \.sin_addr) ?? 4) :
            (MemoryLayout<sockaddr_in6>.offset(of: \.sin6_addr) ?? 8)
        let count = family == AF_INET ? 4 : 16
        let length = max(0, min(count, Int(address.pointee.sa_len) - offset))
        var result = Data()
        if length > 0 {
            result.append(UnsafeRawPointer(address).advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: length)
        }
        result.append(Data(repeating: 0, count: count - length))
        if family == AF_INET6, result[0] == 0xfe, result[1] & 0xc0 == 0x80 {
            result[2] = 0
            result[3] = 0
        }
        return result
    }

    private var advertisedService: NWListener.Service {
        NWListener.Service(
            name: "DownDone-\(deviceID)", type: Self.serviceType, domain: Self.serviceDomain,
            txtRecord: NWTXTRecord([
                "v": "1",
                "id": deviceID,
                "name": deviceName,
                "os": "macos",
                "notes": "1",
                "nv": notesState.revision,
            ])
        )
    }

    private func refreshDiscovery() {
        guard !stopped else { return }
        if shareVisible || browsingFromHome || receivingEnabled {
            if browser == nil { startBrowser() }
        } else {
            stopBrowser()
        }
        if receivingEnabled, listener == nil { startListener() }
    }

    private func startBrowser() {
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: Self.serviceType, domain: Self.serviceDomain),
            using: Self.tcpParameters()
        )
        let id = UUID()
        browserID = id
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                guard let self, self.browserID == id else { return }
                self.updatePeers(results)
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, self.browserID == id else { return }
                switch state {
                case .ready:
                    self.diagnose("mDNS browse ready")
                    self.browserError = nil
                case .waiting, .failed:
                    self.diagnose("mDNS browse unavailable")
                    self.peers = []
                    self.browserError = L10n.t("Local network discovery is unavailable.")
                    if case .failed = state {
                        self.browser = nil
                        self.browserID = nil
                    }
                default:
                    return
                }
                self.refreshError()
            }
        }
        browser.start(queue: .main)
    }

    private func stopBrowser() {
        browserID = nil
        browser?.cancel()
        browser = nil
        peers = []
        browserError = nil
        refreshError()
    }

    private func startListener() {
        do {
            let parameters = Self.tcpParameters()
            parameters.acceptLocalOnly = true
            let listener = try NWListener(using: parameters)
            let id = UUID()
            listenerID = id
            self.listener = listener
            listener.service = advertisedService
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated {
                    guard let self, self.listenerID == id else {
                        connection.forceCancel()
                        return
                    }
                    self.beginReceiving(connection)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, self.listenerID == id else { return }
                    switch state {
                    case .ready:
                        self.diagnose("TCP listen ready")
                        self.listenerError = nil
                    case .waiting, .failed:
                        self.diagnose("TCP listen unavailable")
                        self.listenerError = L10n.t("Local network receiving is unavailable.")
                        if case .failed = state {
                            self.listener = nil
                            self.listenerID = nil
                        }
                    default:
                        return
                    }
                    self.refreshError()
                }
            }
            listener.start(queue: .main)
        } catch {
            listenerError = L10n.t("Local network receiving is unavailable.")
            refreshError()
        }
    }

    private func stopListener() {
        listenerID = nil
        listener?.cancel()
        listener = nil
        listenerError = nil
        refreshError()
    }

    private func updatePeers(_ results: Set<NWBrowser.Result>) {
        var unique: [String: (peer: LANPeer, rank: Int)] = [:]
        for result in results {
            if case .bonjour(let txt) = result.metadata, let raw = txt["id"],
               LANIdentity.normalizedID(raw) == deviceID { continue }
            guard case .bonjour(let txt) = result.metadata, txt["v"] == "1",
                  let advertisedID = txt["id"], let id = LANIdentity.normalizedID(advertisedID), id != deviceID,
                  let name = txt["name"].flatMap(Self.validName),
                  let os = txt["os"], os == "macos" || os == "windows" else {
                diagnose("mDNS rejected TXT")
                continue
            }
            guard unique[id] != nil || unique.count < 128 else {
                diagnose("mDNS rejected limit")
                continue
            }
            let supportsNotes = txt["notes"] == "1"
            let rawRev = txt["nv"]
            let notesRevision = rawRev.flatMap { rev in
                (1...32).contains(rev.utf8.count) && rev.utf8.allSatisfy({
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                }) ? rev : nil
            }
            let peer = LANPeer(
                id: id, name: name, os: os,
                supportsNotes: supportsNotes, notesRevision: notesRevision,
                endpoint: result.endpoint
            )
            let rank = result.interfaces.map { Self.interfaceRank(name: $0.name, type: $0.type) }.max() ?? 0
            if let previous = unique[id], previous.rank > rank ||
                (previous.rank == rank && previous.peer.endpoint.debugDescription <= peer.endpoint.debugDescription) { continue }
            unique[id] = (peer, rank)
        }
        let sorted = unique.values.map(\.peer).sorted { left, right in
            let order = left.name.localizedStandardCompare(right.name)
            return order == .orderedSame ? left.id < right.id : order == .orderedAscending
        }
        if sorted != peers {
            diagnose("mDNS peers=\(sorted.count)")
            for peer in sorted where !peers.contains(peer) {
                diagnose("mDNS \(peer.os) resolved notes=\(peer.supportsNotes)")
            }
            peers = sorted
            let activeIDs = Set(sorted.map(\.id))
            lastSyncedNotesKey = lastSyncedNotesKey.filter { activeIDs.contains($0.key) }
            for (peerID, task) in notesSyncTasks where !activeIDs.contains(peerID) {
                task.cancel()
                notesSyncTasks.removeValue(forKey: peerID)
            }
            syncNotesWithAllPeers(force: false)
        }
    }

    private func syncNotesWithAllPeers(force: Bool, excludePeerID: String? = nil) {
        guard !stopped else { return }
        let localRev = notesState.revision
        for peer in peers where peer.supportsNotes && peer.id != excludePeerID {
            let syncKey = "\(localRev):\(peer.notesRevision ?? "")"
            if !force {
                if peer.notesRevision == localRev {
                    lastSyncedNotesKey[peer.id] = syncKey
                    continue
                }
                if lastSyncedNotesKey[peer.id] == syncKey { continue }
            }
            if notesSyncTasks[peer.id] != nil {
                if force {
                    notesSyncTasks[peer.id]?.cancel()
                    notesSyncTasks.removeValue(forKey: peer.id)
                } else {
                    continue
                }
            }
            let payload = notesState.payload
            notesSyncTasks[peer.id] = Task { [weak self] in
                guard let self else { return }
                defer { self.notesSyncTasks.removeValue(forKey: peer.id) }
                var stage = "connect"
                self.diagnose("notes out \(peer.os) connect")
                do {
                    let socket = try await self.connectForNotes(to: peer.endpoint)
                    stage = "exchange"
                    self.diagnose("notes out exchange")
                    let remote = try await LANTransfer.syncNotes(over: socket, local: payload)
                    self.diagnose("notes out OK")
                    guard !self.stopped else { return }
                    let changed = self.notesState.merge(remote)
                    self.lastSyncedNotesKey[peer.id] = "\(self.notesState.revision):\(peer.notesRevision ?? "")"
                    if changed {
                        self.persistAndBroadcastNotes(excludePeerID: peer.id)
                    }
                } catch {
                    if !Task.isCancelled {
                        self.diagnose("notes out \(stage) \(self.diagnosticCode(error))")
                    }
                }
            }
        }
    }

    private func connectForNotes(to endpoint: NWEndpoint) async throws -> LANConnection {
        try Task.checkCancellation()
        let rawConnection = NWConnection(to: endpoint, using: Self.tcpParameters())
        let connection = LANConnection(rawConnection)
        do {
            try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                            var didResume = false
                            let finish: @MainActor (Result<Void, Error>) -> Void = { result in
                                guard !didResume else { return }
                                didResume = true
                                rawConnection.stateUpdateHandler = nil
                                switch result {
                                case .success: continuation.resume()
                                case .failure(let error): continuation.resume(throwing: error)
                                }
                            }
                            rawConnection.stateUpdateHandler = { state in
                                Task { @MainActor in
                                    switch state {
                                    case .ready:
                                        if Self.isSameSubnet(rawConnection.currentPath) {
                                            finish(.success(()))
                                        } else {
                                            finish(.failure(NotesRouteError.outsideSubnet))
                                        }
                                    case .failed(let error):
                                        finish(.failure(error))
                                    case .cancelled:
                                        finish(.failure(LANError.disconnected))
                                    default:
                                        break
                                    }
                                }
                            }
                        }
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(8))
                        throw LANError.timedOut
                    }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
            } onCancel: {
                connection.close()
            }
            return connection
        } catch {
            connection.close()
            throw error
        }
    }

    nonisolated static func interfaceRank(name: String, type: NWInterface.InterfaceType) -> Int {
        let lower = name.lowercased()
        if ["bridge", "utun", "feth", "lo", "awdl", "llw", "gif", "stf", "vmenet"].contains(where: { lower.hasPrefix($0) }) || type == .loopback { return 0 }
        switch type {
        case .wiredEthernet: return 3
        case .wifi: return 2
        default: return 1
        }
    }

    private static func validName(_ rawValue: String) -> String? {
        let value = rawValue.trimmingCharacters(in: .whitespaces)
        return LANIdentity.isValidName(value) ? value : nil
    }

    nonisolated static func sourceAddress(_ endpoint: NWEndpoint) -> Data? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return address.rawValue
        case .ipv6(let address): return address.isIPv4Mapped ? address.asIPv4?.rawValue : address.rawValue
        default: return nil
        }
    }

    private func beginReceiving(_ rawConnection: NWConnection) {
        guard (receivingEnabled || !outgoingResumes.isEmpty || !incomingResumes.isEmpty), !stopped,
              let address = Self.sourceAddress(rawConnection.endpoint),
              operations.values.filter(\.isIncoming).count < 8,
              operations.values.filter({ $0.isIncoming && $0.address == address }).count < 2,
              incomingConnectionAttempts.admit(address, now: clock.now) else {
            diagnose("TCP in rejected state/address/limit")
            rawConnection.forceCancel()
            return
        }
        diagnose("TCP in accepted IPv\(address.count == 4 ? 4 : 6)")
        let id = UUID()
        let connection = LANConnection(rawConnection)
        let operation = Operation(isIncoming: true, address: address)
        operation.connection = connection
        operations[id] = operation
        armTimeout(id, after: Self.connectionTimeout)
        let progressThrottle = LANProgressThrottle()
        operation.task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await LANTransfer.receiveIncoming(
                    over: connection,
                    approval: { [weak self] offer, code in
                        guard let self else { throw CancellationError() }
                        return try await self.requestApproval(id, offer: offer, code: code)
                    },
                    progress: { [weak self] bytes, total in
                        if await progressThrottle.shouldReport(bytes: bytes, total: total) {
                            await self?.recordProgress(id, bytes: bytes, total: total)
                        }
                    },
                    onNotesSync: { [weak self] remote in
                        guard let self else { throw CancellationError() }
                        return await self.handleIncomingNotesSync(remote)
                    },
                    resume: { [weak self] request in
                        guard let self else { return nil }
                        return await self.resolveResume(request, operationID: id)
                    }
                )
                let rowID = self.resumeOperationRows.removeValue(forKey: id)
                switch result {
                case .file(let delivered):
                    if let rowID {
                        self.completeResumeOperation(id, rowID: rowID, deliveredURL: delivered, sent: false)
                    } else {
                        self.finish(id, deliveredURL: delivered, error: nil)
                    }
                case .sent:
                    if let rowID {
                        self.completeResumeOperation(id, rowID: rowID, deliveredURL: nil, sent: true)
                    } else {
                        self.finish(id, deliveredURL: nil, error: nil)
                    }
                case .notesSynced:
                    self.diagnose("notes in OK")
                    self.finishNotesSync(id)
                }
            } catch let interrupted as LANTransferInterrupted {
                let rowID = self.resumeOperationRows.removeValue(forKey: id) ?? id
                if rowID != id { self.finishResumeOperation(id) }
                self.handleIncomingInterrupted(rowID, state: interrupted.state)
            } catch {
                self.diagnose("TCP in exchange \(self.diagnosticCode(error))")
                if let rowID = self.resumeOperationRows.removeValue(forKey: id) {
                    self.finishResumeOperation(id)
                    self.failResumeRow(rowID, error: error)
                } else {
                    self.finish(id, deliveredURL: nil, error: error)
                }
            }
        }
    }

    private func resolveResume(_ request: LANResumeRequest, operationID: UUID) async -> LANResumeSession? {
        if request.direction == "sender" {
            guard let record = incomingResumes[request.transferID],
                  operations[record.rowID] == nil,
                  record.state.manifestHash == request.manifestHash,
                  record.state.senderID == request.senderID else { return nil }
            resumeOperationRows[operationID] = record.rowID
            beginResumeStreaming(operationID)
            let rowID = record.rowID
            return LANResumeSession(role: .receive(record.state), progress: { [weak self] bytes, total in
                await self?.recordResumeRowProgress(rowID, bytes: bytes, total: total)
            })
        }
        if request.direction == "receiver" {
            guard let record = outgoingResumes[request.transferID],
                  operations[record.rowID] == nil,
                  record.state.manifestHash == request.manifestHash,
                  record.state.identity.id == request.senderID else { return nil }
            resumeOperationRows[operationID] = record.rowID
            beginResumeStreaming(operationID)
            let rowID = record.rowID
            return LANResumeSession(role: .send(record.state), progress: { [weak self] bytes, total in
                await self?.recordResumeRowProgress(rowID, bytes: bytes, total: total)
            })
        }
        return nil
    }

    private func handleIncomingInterrupted(_ rowID: UUID, state: LANReceiverResumeState) {
        let peer = peers.first { $0.id == state.senderID }
        incomingResumes[state.transferID] = IncomingResumeRecord(rowID: rowID, state: state, peer: peer)
        if operations[rowID] != nil {
            markInterrupted(rowID)
        } else {
            updateTransfer(rowID) {
                $0.state = .interrupted
                $0.code = nil
                $0.requiresCodeConfirmation = false
                $0.bytesPerSecond = 0
                $0.error = nil
            }
        }
        onFinished?(rowID, .failure(LANError.disconnected))
    }

    private func recordResumeRowProgress(_ rowID: UUID, bytes: UInt64, total: UInt64) {
        let now = clock.now
        var speed = 0.0
        if let previous = resumeRowSamples[rowID] {
            let components = previous.instant.duration(to: now).components
            let elapsed = Double(components.seconds) + Double(components.attoseconds) / 1e18
            guard elapsed > 0, elapsed >= 0.15 || bytes == total else { return }
            speed = Double(bytes - min(bytes, previous.bytes)) / elapsed
            resumeRowSamples[rowID] = (now, bytes)
        } else {
            resumeRowSamples[rowID] = (now, bytes)
        }
        updateTransfer(rowID) {
            $0.state = .transferring
            $0.code = nil
            $0.requiresCodeConfirmation = false
            $0.bytes = bytes
            $0.totalBytes = total
            $0.bytesPerSecond = speed
        }
        if let item = transfers.first(where: { $0.id == rowID }), item.isIncoming {
            onProgress?(rowID, DownloadEngineProgress(
                bytes: Int64(clamping: bytes), totalBytes: Int64(clamping: total),
                speed: speed, p2pRoute: .lan
            ))
        }
    }

    private func beginResumeStreaming(_ operationID: UUID) {
        guard let operation = operations[operationID] else { return }
        operation.timeout?.cancel()
        operation.isTransferring = true
        updateSleepAssertion()
    }

    private func failResumeRow(_ rowID: UUID, error: Error) {
        resumeRowSamples.removeValue(forKey: rowID)
        if Self.isResumable(error) {
            updateTransfer(rowID) {
                $0.state = .interrupted
                $0.bytesPerSecond = 0
                $0.error = nil
            }
        } else {
            discardOutgoingRecords(rowID: rowID)
            incomingResumes = incomingResumes.filter { $0.value.rowID != rowID }
            updateTransfer(rowID) {
                $0.state = .failed
                $0.bytesPerSecond = 0
                $0.error = error.localizedDescription
            }
        }
    }

    private func completeResumeOperation(_ operationID: UUID, rowID: UUID, deliveredURL: URL?, sent: Bool) {
        resumeRowSamples.removeValue(forKey: rowID)
        finishResumeOperation(operationID)
        if sent {
            discardOutgoingRecords(rowID: rowID)
        } else {
            incomingResumes = incomingResumes.filter { $0.value.rowID != rowID }
        }
        updateTransfer(rowID) {
            $0.state = .completed
            $0.bytes = $0.totalBytes
            $0.bytesPerSecond = 0
            $0.error = nil
            $0.deliveredURL = deliveredURL
        }
        if let deliveredURL, let item = transfers.first(where: { $0.id == rowID }) {
            completedIncoming = item
        }
    }

    private func finishResumeOperation(_ id: UUID) {
        guard let operation = operations.removeValue(forKey: id) else { return }
        operation.timeout?.cancel()
        operation.connection?.close()
        resumePendingDecisions(id, operation: operation, error: LANError.disconnected)
        updateSleepAssertion()
    }

    private func handleIncomingNotesSync(_ remote: LANNotesPayload) -> LANNotesPayload {
        let changed = notesState.merge(remote)
        if changed {
            persistAndBroadcastNotes()
        }
        return notesState.payload
    }

    private func finishNotesSync(_ id: UUID) {
        guard let operation = operations.removeValue(forKey: id) else { return }
        operation.timeout?.cancel()
        operation.connection?.close()
    }

    private func requestConfirmation(_ id: UUID, code: String) async throws -> Bool {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, let operation = operations[id], operation.interruption == nil else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                operation.confirmation = continuation
                updateTransfer(id) {
                    $0.state = .waiting
                    $0.code = code
                    $0.requiresCodeConfirmation = true
                }
                armTimeout(id, after: .seconds(LANTransfer.approvalSeconds))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelPendingDecision(id) }
        }
    }

    private func requestApproval(_ id: UUID, offer: LANOffer, code: String) async throws -> URL? {
        try Task.checkCancellation()
        guard receivingEnabled, let operation = operations[id], operation.interruption == nil,
              let senderID = LANIdentity.normalizedID(offer.senderID), senderID != deviceID,
              !operations.values.contains(where: { $0.isIncoming && $0.peerID == senderID }),
              operation.address.map({ addressAttempts.admit($0, now: clock.now) }) ?? true,
              deviceAttempts.admit(senderID, now: clock.now) else { return nil }
        let savedDirectory = offer.deviceKey.flatMap { trustedSenders[$0.base64EncodedString()] }
        let destination = savedDirectory.flatMap(LANStaging.availableDestination)
        guard destination != nil || incoming == nil else { return nil }
        operation.peerID = senderID
        insertTransfer(LANTransferItem(
            id: id, name: offer.shareName, peerName: offer.senderName, isIncoming: true,
            state: .waiting, code: code, totalBytes: offer.totalBytes
        ))
        if let destination {
            operation.accepted = true
            armTimeout(id, after: Self.peerDecisionTimeout)
            onAccepted?(id, offer, destination)
            return destination
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, operation.interruption == nil else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                operation.approval = continuation
                incoming = LANIncomingRequest(
                    id: id, offer: offer, code: code,
                    expiresAt: Date().addingTimeInterval(TimeInterval(LANTransfer.approvalSeconds))
                )
                showIncomingRequest()
                armTimeout(id, after: .seconds(LANTransfer.approvalSeconds))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelPendingDecision(id) }
        }
    }

    private func showIncomingRequest() {
        if let app = NSApp, app.activationPolicy() != .prohibited {
            app.requestUserAttention(.criticalRequest)
            (app.keyWindow ?? app.windows.first(where: { $0.isVisible }))?.makeKeyAndOrderFront(nil)
        }
    }

    private func armTimeout(_ id: UUID, after delay: Duration) {
        guard let operation = operations[id] else { return }
        operation.timeout?.cancel()
        operation.timeout = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            guard let self, let operation = self.operations[id] else { return }
            let error: Error = operation.waitingError.map { LANConnectionDiagnostic.waitingTimeout($0.localizedDescription) } ?? LANError.timedOut
            self.interrupt(id, with: error)
        }
    }

    private func interrupt(_ id: UUID, with error: Error) {
        guard let operation = operations[id], operation.interruption == nil else { return }
        operation.interruption = error
        operation.timeout?.cancel()
        operation.connection?.close()
        operation.task?.cancel()
        resumePendingDecisions(id, operation: operation, error: error)
    }

    private func resumePendingDecisions(_ id: UUID, operation: Operation, error: Error) {
        if incoming?.id == id { incoming = nil }
        let confirmation = operation.confirmation
        let approval = operation.approval
        operation.confirmation = nil
        operation.approval = nil
        confirmation?.resume(throwing: error)
        approval?.resume(throwing: error)
    }

    private func cancelPendingDecision(_ id: UUID) {
        guard let operation = operations[id] else { return }
        resumePendingDecisions(id, operation: operation, error: CancellationError())
    }

    private func recordProgress(_ id: UUID, bytes: UInt64, total: UInt64) {
        guard let operation = operations[id], operation.interruption == nil else { return }
        let now = clock.now
        var speed = 0.0
        if let previous = operation.progressSample {
            let components = previous.instant.duration(to: now).components
            let elapsed = Double(components.seconds) + Double(components.attoseconds) / 1e18
            guard elapsed > 0, elapsed >= 0.15 || bytes == total else { return }
            speed = Double(bytes - min(bytes, previous.bytes)) / elapsed
        }
        operation.progressSample = (now, bytes)
        if !operation.isTransferring {
            operation.isTransferring = true
            operation.timeout?.cancel()
            updateSleepAssertion()
        }
        updateTransfer(id) {
            $0.state = .transferring
            $0.code = nil
            $0.requiresCodeConfirmation = false
            $0.bytes = bytes
            $0.totalBytes = total
            $0.bytesPerSecond = speed
        }
        if operation.accepted {
            onProgress?(id, DownloadEngineProgress(
                bytes: Int64(clamping: bytes), totalBytes: Int64(clamping: total), speed: speed, p2pRoute: .lan
            ))
        }
    }

    private func finish(_ id: UUID, deliveredURL: URL?, error: Error?) {
        guard let operation = operations.removeValue(forKey: id) else { return }
        let failure = error.map { operation.interruption ?? (Task.isCancelled ? CancellationError() : $0) }
        operation.timeout?.cancel()
        operation.connection?.close()
        resumePendingDecisions(id, operation: operation, error: failure ?? CancellationError())
        updateSleepAssertion()
        updateTransfer(id) {
            $0.code = nil
            $0.requiresCodeConfirmation = false
            $0.bytesPerSecond = 0
            $0.deliveredURL = deliveredURL
            if let failure {
                if failure is CancellationError {
                    $0.state = .cancelled
                } else if (failure as? LANError) == .declined {
                    $0.state = .declined
                    $0.error = failure.localizedDescription
                } else {
                    $0.state = .failed
                    $0.error = failure.localizedDescription
                }
            } else {
                $0.state = .completed
                $0.bytes = $0.totalBytes
            }
        }
        if operation.accepted {
            if let deliveredURL {
                onFinished?(id, .success(deliveredURL))
                if !stopped {
                    completedIncoming = transfers.first { $0.id == id }
                }
            } else {
                onFinished?(id, .failure(failure ?? LANError.disconnected))
            }
        }
    }

    private func updateSleepAssertion() {
        if operations.values.contains(where: \.isTransferring) {
            sleepPreventer.acquire()
        } else {
            sleepPreventer.release()
        }
    }

    private func insertTransfer(_ item: LANTransferItem) {
        transfers.insert(item, at: 0)
        if transfers.count > 48, let last = transfers.lastIndex(where: { operations[$0.id] == nil }) {
            transfers.remove(at: last)
        }
    }

    private func updateTransfer(_ id: UUID, _ update: (inout LANTransferItem) -> Void) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        update(&transfers[index])
    }

    private func setActionError(_ error: String?) {
        actionError = error
        refreshError()
    }

    private func refreshError() {
        discoveryError = actionError ?? listenerError ?? browserError
    }
}
