import Combine
import Foundation

enum SharedSpaceSortOrder: String, Codable, Equatable, Sendable, CaseIterable {
    case name
    case size
    case updatedAt = "updated_at"
    case owner
}

enum SharedSpaceSectionTab: String, Equatable, Sendable {
    case directTransfer
    case spaces
}

struct SharedSpaceBoardBounds: Equatable, Sendable {
    let minX: Double
    let minY: Double
    let maxX: Double
    let maxY: Double
}

@MainActor
final class SharedSpacesManager: ObservableObject {
    @Published private(set) var spaces: [SharedSpaceDocument] = []
    @Published var selectedSpaceId: String?
    @Published private(set) var bindingHealthByItemId: [String: SharedSpaceBindingHealth] = [:]
    @Published private(set) var liveFileStatusBySpaceId: [String: [String: SpaceLiveFileStatus]] = [:]
    @Published private(set) var activeInviteLinks: [String: SharedSpaceInviteLink] = [:]
    @Published var lastError: String?

    private var hosts: [String: SharedSpaceHostSession] = [:]

    private var transitions = Set<String>()

    #if DEBUG
    struct WaitingGuest: Identifiable {
        let id: String
        let name: String
        let deviceId: String
    }
    @Published private(set) var waitingGuests: [String: [WaitingGuest]] = [:]
    private var pendingRead: [String: Task<Void, Never>] = [:]

    private func refreshRequests(_ id: String) {
        pendingRead.removeValue(forKey: id)?.cancel()
        guard let host = hosts[id] else {
            waitingGuests[id] = nil
            return
        }
        pendingRead[id] = Task { [weak self] in
            let requests = await host.pendingRequests
            guard !Task.isCancelled, let self, self.hosts[id] === host else { return }
            self.waitingGuests[id] = requests.map {
                WaitingGuest(id: $0.requestId, name: $0.displayName, deviceId: $0.deviceId)
            }
            self.pendingRead[id] = nil
        }
    }

    func decideRequest(spaceId: String, requestId: String, role: SpaceRole?) async throws {
        guard !transitions.contains(spaceId), let host = hosts[spaceId] else {
            throw SharedSpaceHostSession.Failure.invalidMessage
        }
        defer { refreshRequests(spaceId) }
        if let role { try await host.approve(requestId: requestId, role: role) }
        else { try await host.deny(requestId: requestId) }
    }

    /// The PIN never enters the published document or the invitation URL.
    func hostedPIN(for link: SharedSpaceInviteLink) async -> String? {
        guard let host = hosts[link.spaceId] else { return nil }
        let (current, pin) = await host.invitation()
        guard current == link, hosts[link.spaceId] === host,
              activeInviteLinks[link.spaceId] == link, !transitions.contains(link.spaceId) else { return nil }
        return pin
    }
    #endif

    /// Publish the invitation only after the server authenticates this organizer.
    func createHostedSpace(title: String, organizerName: String, temporary: Bool = false,
                           manualApproval: Bool = false,
                           origin: URL = P2PShareConstants.defaultBaseURL) async throws -> SharedSpaceHostSession {
        let (_, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        let created = try access.createSpace(title: title, mode: temporary ? .board : .folder, organizerIdentity: identity,
                                              organizerDisplayName: organizerName, originURL: origin)
        let id = created.document.space.spaceId
        defer { reloadFromStore() }
        if manualApproval {
            try access.setManualApproval(true, spaceId: id, actorDeviceId: identity.deviceId, nowMs: currentMs)
        }
        let host = try await SharedSpaceHostSession.start(created: created, identity: identity, access: access,
                                                           keyStore: keyStore)
        await host.setManualApproval(manualApproval)
        attach(host, link: created.inviteLink)
        return host
    }

    private var currentMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private func attach(_ host: SharedSpaceHostSession, link: SharedSpaceInviteLink) {
        let id = link.spaceId
        hosts[id] = host
        selectedSpaceId = id
        activeInviteLinks[id] = link
        Task { [weak self, weak host] in
            guard let self, let host else { return }
            await host.setFileStatusHandler { [weak self, weak host] event in
                Task { @MainActor [weak self, weak host] in
                    guard let self, let host, self.hosts[id] === host else { return }
                    self.applyLiveFileStatusEvent(event, spaceId: id)
                }
            }
            let initial = await host.allFileStatuses()
            if self.hosts[id] === host, !initial.isEmpty {
                self.liveFileStatusBySpaceId[id] = initial
            }
            await host.reverifyOrganizerFiles()
        }
        Task { [weak self] in
            do {
                try await host.run { [weak self, weak host] in
                    guard let self, let host, self.hosts[id] === host else { return }
                    self.reloadFromStore()
                    #if DEBUG
                    self.refreshRequests(id)
                    #endif
                }
            } catch {
                if self?.hosts[id] === host { self?.lastError = error.localizedDescription }
            }
            if self?.hosts[id] === host {
                self?.hosts[id] = nil
                self?.liveFileStatusBySpaceId[id] = nil
                #if DEBUG
                self?.refreshRequests(id)
                #endif
                self?.activeInviteLinks[id] = nil
                self?.reloadFromStore()
            }
        }
    }

    private func applyLiveFileStatusEvent(_ event: SpaceFileStatusEvent, spaceId: String) {
        switch event {
        case .snapshot(let map, _, _):
            liveFileStatusBySpaceId[spaceId] = map
        case .updated(let changed, let removedIds, _, _):
            var current = liveFileStatusBySpaceId[spaceId] ?? [:]
            for status in changed {
                current[status.itemId] = status
            }
            for itemId in removedIds {
                current.removeValue(forKey: itemId)
            }
            liveFileStatusBySpaceId[spaceId] = current
        case .cleared:
            liveFileStatusBySpaceId[spaceId] = nil
        }
    }

    func liveFileStatus(spaceId: String, itemId: String) -> SpaceLiveFileStatus? {
        liveFileStatusBySpaceId[spaceId]?[itemId]
    }

    func reverifyHostedOrganizerFiles(spaceId: String, itemIds: [String]? = nil) async {
        guard let host = hosts[spaceId] else { return }
        await host.reverifyOrganizerFiles(itemIds: itemIds)
    }

    func enqueueHostedDownload(spaceId: String, itemId: String, destination: URL,
                               queue: DownloadManager) -> UUID? {
        guard !transitions.contains(spaceId), let host = hosts[spaceId],
              let live = liveFileStatus(spaceId: spaceId, itemId: itemId), live.isOriginalVerified else { return nil }
        return queue.enqueueSpaceFile(session: host, itemId: itemId, contentVersion: live.contentVersion,
                                      destination: destination)
    }

    func prepareHostedDownload(
        spaceId: String,
        itemId: String,
        requesterDeviceId: String,
        organizerOnline: Bool? = nil,
        expectedBindingId: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) async -> SpaceFileAvailabilityResolution {
        guard let host = hosts[spaceId] else {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .organizerOffline,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .organizerOffline,
                canRequestDownload: false
            )
        }
        return await host.prepareFileDownload(
            itemId: itemId,
            requesterDeviceId: requesterDeviceId,
            organizerOnline: organizerOnline,
            expectedBindingId: expectedBindingId,
            nowMs: nowMs
        )
    }

    func issueHostedVerifiedTransferGrant(
        spaceId: String,
        itemId: String,
        requesterDeviceId: String,
        organizerOnline: Bool? = nil,
        expectedBindingId: String? = nil,
        transferId: String = "xfer-\(UUID().uuidString.lowercased())",
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) async throws -> SpaceTransferGrant {
        guard let host = hosts[spaceId] else {
            throw SharedSpaceTransferError.itemUnavailable(.organizerOffline)
        }
        return try await host.issueVerifiedTransferGrant(
            itemId: itemId,
            requesterDeviceId: requesterDeviceId,
            organizerOnline: organizerOnline,
            expectedBindingId: expectedBindingId,
            transferId: transferId,
            nowMs: nowMs
        )
    }

    func setHostedManualApproval(_ enabled: Bool, spaceId: String) async throws {
        guard !transitions.contains(spaceId), let host = hosts[spaceId] else {
            throw SharedSpaceHostSession.Failure.invalidMessage
        }
        let (_, access, _, _) = try ensureEngines()
        try access.setManualApproval(enabled, spaceId: spaceId, actorDeviceId: ensureIdentity().deviceId, nowMs: currentMs)
        await host.setManualApproval(enabled)
        reloadFromStore()
    }

    enum HostedAction: String { case pause, reopen, save, delete }

    @discardableResult
    func changeHostedSpace(_ action: HostedAction, spaceId: String) async throws -> SharedSpaceHostSession? {
        guard transitions.insert(spaceId).inserted else { throw SharedSpaceHostSession.Failure.invalidMessage }
        defer { transitions.remove(spaceId); reloadFromStore() }
        let (store, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        guard let doc = try store.loadSpaceDocument(spaceId: spaceId),
              doc.space.organizerDeviceId == identity.deviceId,
              doc.space.spaceId == spaceId,
              doc.members.contains(where: {
                  $0.deviceId == identity.deviceId && $0.publicKeyB64 == identity.publicKeyB64 &&
                  $0.status == .approved && $0.role == .organizer && $0.accessGeneration == doc.space.accessGeneration
              }),
              var credential = try keyStore.hostCredential(spaceId),
              credential.token.utf8.count == 43,
              let token = try? P2PCrypto.base64UrlDecode(credential.token), token.count == 32,
              P2PCrypto.base64UrlEncode(token) == credential.token,
              credential.spaceId == spaceId, credential.organizer == identity.deviceId else {
            throw SharedSpaceAccessError.unauthorizedRole
        }
        if action != .delete {
            let local = try access.evaluateExpiration(spaceId: spaceId, nowMs: currentMs)
            if local == .closed { throw SharedSpaceAccessError.spaceClosed }
            if local == .expired { throw SharedSpaceAccessError.spaceExpired }
        }
        if action == .save && doc.space.mode == .folder { return hosts[spaceId] }
        if action == .reopen, let host = hosts[spaceId] { return host }
        let started = currentMs
        let state: SpaceState
        do {
            state = try await SharedSpaceHostSession.control(action, credential: credential)
        } catch SharedSpaceHostSession.Failure.roomMissing where action == .reopen {
            // The signaling store is ephemeral. Only explicit Reopen may republish a saved room.
            // Preserve its original expiry and do not rotate locally until registration succeeds.
            let local = try access.evaluateExpiration(spaceId: spaceId, nowMs: currentMs)
            guard local == .active || local == .paused else { throw SharedSpaceHostSession.Failure.registration }
            credential = try await SharedSpaceHostSession.register(space: doc.space, origin: credential.origin,
                                                                   identity: identity, keyStore: keyStore)
            state = .active
        }
        if let old = hosts.removeValue(forKey: spaceId) {
            liveFileStatusBySpaceId[spaceId] = nil
            await old.stop()
        }
        #if DEBUG
        refreshRequests(spaceId)
        #endif
        activeInviteLinks[spaceId] = nil
        switch action {
        case .delete:
            _ = try access.closeSpaceForAll(spaceId: spaceId, actorDeviceId: identity.deviceId, nowMs: started)
            return nil
        case .pause:
            try access.setPaused(true, spaceId: spaceId, actorDeviceId: identity.deviceId, nowMs: started)
            return nil
        case .save:
            try access.saveSpace(spaceId: spaceId, actorDeviceId: identity.deviceId, nowMs: started)
            if state == .paused { return nil }
        case .reopen:
            try access.setPaused(false, spaceId: spaceId, actorDeviceId: identity.deviceId, nowMs: currentMs)
        }
        let link = try access.rotateInvite(spaceId: spaceId, actorDeviceId: identity.deviceId,
                                           originURL: credential.origin, nowMs: currentMs)
        let host = try await SharedSpaceHostSession.connect(credential, invite: link, access: access,
                                                            identity: identity)
        await host.setManualApproval(doc.space.manualApproval == true)
        attach(host, link: link)
        return host
    }

    func revokeHostedDevice(spaceId: String, deviceId: String, rotateInvitation: Bool = true) async throws {
        guard !transitions.contains(spaceId), let host = hosts[spaceId] else {
            throw SharedSpaceHostSession.Failure.invalidMessage
        }
        try await host.revoke(deviceId: deviceId, rotateInvitation: rotateInvitation)
        let (link, _) = await host.invitation()
        guard hosts[spaceId] === host else { throw SharedSpaceHostSession.Failure.registration }
        activeInviteLinks[spaceId] = link
        reloadFromStore()
    }

    func rotateHostedInvite(spaceId: String) async throws {
        guard !transitions.contains(spaceId), let host = hosts[spaceId] else { throw SharedSpaceHostSession.Failure.registration }
        try await host.rotate()
        let (link, _) = await host.invitation()
        guard hosts[spaceId] === host else { throw SharedSpaceHostSession.Failure.registration }
        activeInviteLinks[spaceId] = link
        reloadFromStore()
    }

    func hostedInvite(spaceId: String) -> SharedSpaceInviteLink? {
        hosts[spaceId] == nil ? nil : activeInviteLinks[spaceId]
    }

    func setHostedDragHandler(
        spaceId: String,
        handler: (@Sendable (SharedSpaceHostSession.DragEvent) -> Void)?
    ) async {
        guard let host = hosts[spaceId] else { return }
        await host.setDragHandler(handler)
    }

    func beginHostedDrag(
        spaceId: String,
        itemId: String,
        revision: UInt64,
        zoneId: String? = nil,
        zoneRevision: UInt64? = nil
    ) async -> String? {
        guard !transitions.contains(spaceId), let host = hosts[spaceId] else { return nil }
        return await host.beginOrganizerDrag(
            itemId: itemId,
            revision: revision,
            zoneId: zoneId,
            zoneRevision: zoneRevision
        )
    }

    func beginHostedZoneDrag(spaceId: String, zoneId: String, revision: UInt64) async -> String? {
        guard !transitions.contains(spaceId), let host = hosts[spaceId] else { return nil }
        return await host.beginOrganizerZoneDrag(zoneId: zoneId, revision: revision)
    }

    @discardableResult
    func previewHostedDrag(spaceId: String, token: String, point: SpaceCursor.Point) async -> Bool {
        guard !transitions.contains(spaceId), let host = hosts[spaceId] else { return false }
        return await host.previewOrganizerDrag(token: token, point: point)
    }

    @discardableResult
    func cancelHostedDrag(spaceId: String, token: String) async -> Bool {
        guard let host = hosts[spaceId] else { return false }
        return await host.cancelOrganizerDrag(token: token)
    }

    func finishHostedDrag(
        spaceId: String,
        token: String,
        itemId: String,
        revision: UInt64,
        point: SpaceCursor.Point,
        zoneId: String? = nil,
        zoneRevision: UInt64? = nil
    ) async -> SharedSpaceHostSession.OrganizerDragFinishResult {
        guard !transitions.contains(spaceId), let host = hosts[spaceId] else {
            return SharedSpaceHostSession.OrganizerDragFinishResult(status: .denied, revision: nil)
        }
        return await host.finishOrganizerDrag(
            token: token,
            itemId: itemId,
            revision: revision,
            point: point,
            zoneId: zoneId,
            zoneRevision: zoneRevision
        )
    }

    func finishHostedZoneDrag(
        spaceId: String,
        token: String,
        zoneId: String,
        revision: UInt64,
        point: SpaceCursor.Point
    ) async -> SharedSpaceHostSession.OrganizerDragFinishResult {
        guard !transitions.contains(spaceId), let host = hosts[spaceId] else {
            return SharedSpaceHostSession.OrganizerDragFinishResult(status: .denied, revision: nil)
        }
        return await host.finishOrganizerZoneDrag(
            token: token,
            zoneId: zoneId,
            revision: revision,
            point: point
        )
    }

    func hostedActiveDrags(spaceId: String) async -> [SharedSpaceHostSession.ActiveDragState] {
        guard let host = hosts[spaceId] else { return [] }
        return await host.activeDrags()
    }

    func hostedDisplayPosition(spaceId: String, forZone zoneId: String) async -> SpaceCursor.Point? {
        guard let doc = spaces.first(where: { $0.space.spaceId == spaceId }) else { return nil }
        if let host = hosts[spaceId] {
            return await host.displayPosition(forZone: zoneId, in: doc)
        }
        guard let zone = doc.canvasZone(zoneId) else { return nil }
        return SpaceCursor.Point(x: zone.boardPosition.x, y: zone.boardPosition.y)
    }

    func hostedDisplayPosition(spaceId: String, forItem itemId: String) async -> SpaceCursor.Point? {
        guard let doc = spaces.first(where: { $0.space.spaceId == spaceId }) else { return nil }
        if let host = hosts[spaceId] {
            return await host.displayPosition(forItem: itemId, in: doc)
        }
        guard let item = doc.items.first(where: { $0.itemId == itemId && !$0.deleted }),
              let world = doc.worldPosition(for: item) else { return nil }
        return SpaceCursor.Point(x: world.x, y: world.y)
    }

    func stopHosting(spaceId: String) {
        if let host = hosts.removeValue(forKey: spaceId) {
            liveFileStatusBySpaceId[spaceId] = nil
            #if DEBUG
            refreshRequests(spaceId)
            #endif
            activeInviteLinks[spaceId] = nil
            Task { await host.stop() }
        }
    }

    #if DEBUG
    func attachTestHost(_ host: SharedSpaceHostSession, spaceId: String) {
        hosts[spaceId] = host
    }

    func detachTestHost(spaceId: String) {
        hosts.removeValue(forKey: spaceId)
    }
    #endif

    private let storeDirectoryURL: URL?
    private let keyStore: any SharedSpaceKeyStore
    private var cachedStore: SharedSpaceStore?
    private var cachedIdentity: SharedSpaceDeviceIdentity?
    private var accessController: SharedSpaceAccessController?
    private var syncEngine: SharedSpaceSyncEngine?
    private var transferEngine: SharedSpaceTransferEngine?

    init(
        storeDirectoryURL: URL? = nil,
        keyStore: any SharedSpaceKeyStore = KeychainSharedSpaceKeyStore()
    ) {
        self.storeDirectoryURL = storeDirectoryURL
        self.keyStore = keyStore
    }

    var organizerNoticeText: String {
        L10n.t("The organizer's device stores the authoritative catalog and approves new participants. When the organizer is offline, saved snapshots remain readable, while changes and new transfers are paused.")
    }

    func reloadFromStore(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        do {
            let store = try ensureStore()
            let (_, access, _, _) = try ensureEngines()
            let docs = try store.listSpaceDocuments()
            var updated: [SharedSpaceDocument] = []
            for var doc in docs {
                if let state = try? access.evaluateExpiration(spaceId: doc.space.spaceId, nowMs: nowMs) {
                    doc.space.state = state
                }
                updated.append(doc)
            }
            for doc in updated where doc.space.state == .active {
                let id = doc.space.spaceId
                if let host = hosts[id], let old = spaces.first(where: { $0.space.spaceId == id }),
                   old.space.catalogRevision < doc.space.catalogRevision {
                    let revision = doc.space.catalogRevision
                    Task { await host.catalogChanged(revision) }
                }
            }
            self.spaces = updated
            if selectedSpaceId == nil || !updated.contains(where: { $0.space.spaceId == selectedSpaceId }) {
                self.selectedSpaceId = updated.first?.space.spaceId
            }
            if let currentId = selectedSpaceId {
                refreshLocalBindingsHealth(spaceId: currentId)
            }
            self.lastError = nil
        } catch {
            self.lastError = error.localizedDescription
        }
    }

    @discardableResult
    func createSpace(
        title: String,
        mode: SpaceMode,
        organizerDisplayName: String = Host.current().localizedName ?? "Mac",
        deviceLabel: String? = "macOS",
        lifetimeSeconds: Int64? = nil,
        originURL: URL = P2PShareConstants.defaultBaseURL,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> CreatedSharedSpaceResult {
        let (_, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        let created = try access.createSpace(
            title: title,
            mode: mode,
            organizerIdentity: identity,
            organizerDisplayName: organizerDisplayName,
            deviceLabel: deviceLabel,
            lifetimeSeconds: lifetimeSeconds,
            originURL: originURL,
            nowMs: nowMs
        )
        activeInviteLinks[created.document.space.spaceId] = created.inviteLink
        selectedSpaceId = created.document.space.spaceId
        reloadFromStore(nowMs: nowMs)
        return created
    }

    @discardableResult
    func publishLocalURLs(
        spaceId: String,
        urls: [URL],
        parentFolderId: String? = nil,
        canvasPoints: [SpaceCanvasPoint]? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpacePublishReport {
        let (_, _, sync, transfer) = try ensureEngines()
        let identity = try ensureIdentity()
        let (report, ops) = try sync.prepareLocalPublish(
            spaceId: spaceId,
            identity: identity,
            urls: urls,
            parentFolderId: parentFolderId,
            canvasPoints: canvasPoints,
            nowMs: nowMs
        )
        for op in ops {
            _ = try sync.applySignedOperation(spaceId: spaceId, operation: op, nowMs: nowMs)
        }
        for binding in report.createdBindings {
            _ = try? transfer.cacheBindingSha256(spaceId: spaceId, itemId: binding.itemId)
        }
        reloadFromStore(nowMs: nowMs)
        refreshLocalBindingsHealth(spaceId: spaceId)
        return report
    }

    /// Runs user-requested imports through the same catalog commands used by file drops and paste.
    /// Clipboard access and file reads remain the caller's responsibility and occur only after an explicit action.
    @discardableResult
    func importCanvasCommands(
        spaceId: String,
        commands: [SharedSpaceImportCommand],
        at point: SpaceCanvasPoint,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> [SpaceItem] {
        guard point.isValidCanvasPoint else { throw SpaceCanvasError.invalidGeometry("invalid import point") }
        var created: [SpaceItem] = []
        let placements = commands.flatMap { SharedSpaceCanvasCommands.importPlacements(for: $0, at: point) }
        let points = SharedSpaceCanvasCommands.batchPoints(at: point, count: placements.count)
        for (placement, placementPoint) in zip(placements, points) {
            switch placement.command {
            case .files(let urls):
                let report = try publishLocalURLs(spaceId: spaceId, urls: urls,
                                                  canvasPoints: [placementPoint], nowMs: nowMs)
                created.append(contentsOf: report.publishedItems.filter { $0.kind == .file || $0.kind == .folder })
            case .text(let text, let title):
                created.append(try createNote(spaceId: spaceId, title: title, noteText: text,
                                              boardPosition: Self.frame(at: placementPoint), nowMs: nowMs))
            case .link(let url, let title):
                created.append(try createLink(spaceId: spaceId, title: title ?? "", urlString: url,
                                              boardPosition: Self.frame(at: placementPoint), nowMs: nowMs))
            case .image(let bytes, let fileExtension):
                let storeRoot = try ensureStore().rootDirectory
                let snapshotStore = try SharedSpaceSnapshotStore(directoryURL: storeRoot.appendingPathComponent("snapshots", isDirectory: true))
                let reference = try snapshotStore.retainImage(bytes, fileExtension: fileExtension)
                let snapshotURL = snapshotStore.directoryURL.appendingPathComponent(reference, isDirectory: false)
                do {
                    let report = try publishLocalURLs(spaceId: spaceId, urls: [snapshotURL],
                                                      canvasPoints: [placementPoint], nowMs: nowMs)
                    guard let item = report.publishedItems.first(where: { $0.kind == .file }) else {
                        try snapshotStore.release(reference, remainingReferences: 0)
                        throw SharedSpaceSyncError.invalidOperationPayload("image import did not create a file")
                    }
                    if let refreshed = try ensureStore().loadSpaceDocument(spaceId: spaceId)?.items.first(where: { $0.itemId == item.itemId }) {
                        created.append(refreshed)
                    }
                } catch {
                    if let current = try? ensureStore().loadSpaceDocument(spaceId: spaceId) {
                        let activeReferences = current.items.filter { !$0.deleted && $0.file?.relativePath == reference }.count
                        try? snapshotStore.release(reference, remainingReferences: activeReferences)
                    }
                    throw error
                }
            }
        }
        return created
    }

    private static func frame(at point: SpaceCanvasPoint) -> SpaceBoardPosition {
        SpaceBoardPosition(x: point.x, y: point.y, width: 240, height: 160, zIndex: 1)
    }

    func refreshLocalBindingsHealth(
        spaceId: String,
        volumeIdByItemId: [String: String] = [:]
    ) {
        do {
            let store = try ensureStore()
            let (_, _, _, transfer) = try ensureEngines()
            let bindings = try store.loadLocalBindings(spaceId: spaceId)
            var next: [String: SharedSpaceBindingHealth] = bindingHealthByItemId
            for binding in bindings {
                next[binding.itemId] = transfer.inspectLocalBinding(
                    binding,
                    currentVolumeId: volumeIdByItemId[binding.itemId]
                )
            }
            bindingHealthByItemId = next
        } catch {
            lastError = error.localizedDescription
        }
    }

    @discardableResult
    func relinkItem(
        spaceId: String,
        itemId: String,
        candidateURL: URL,
        candidateVolumeId: String = "local-volume",
        candidateVolumeName: String = "Local",
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpaceRelinkResult {
        let (_, _, _, transfer) = try ensureEngines()
        let result = try transfer.relinkLocalFile(
            spaceId: spaceId,
            itemId: itemId,
            candidateURL: candidateURL,
            candidateVolumeId: candidateVolumeId,
            candidateVolumeName: candidateVolumeName,
            nowMs: nowMs
        )
        refreshLocalBindingsHealth(spaceId: spaceId)
        if let host = hosts[spaceId] {
            Task { [weak host] in
                guard let host else { return }
                await host.invalidateOrganizerBinding(itemId: itemId)
                await host.reverifyOrganizerFiles(itemIds: [itemId])
            }
        }
        return result
    }

    func unpublishItem(
        spaceId: String,
        itemId: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws {
        let store = try ensureStore()
        let (_, _, sync, _) = try ensureEngines()
        let identity = try ensureIdentity()
        guard let doc = try store.loadSpaceDocument(spaceId: spaceId),
              let item = doc.items.first(where: { $0.itemId == itemId }) else {
            return
        }
        let op = try identity.signOperation(
            SpaceOperation(
                opId: "op-\(UUID().uuidString.lowercased())",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: identity.deviceId,
                baseItemRevision: item.revision,
                action: .unpublishItem,
                targetItemId: itemId,
                accessGeneration: doc.space.accessGeneration,
                createdAtMs: nowMs,
                payloadJson: "{}",
                signatureB64: ""
            )
        )
        _ = try sync.applySignedOperation(spaceId: spaceId, operation: op, nowMs: nowMs)
        if let reference = item.file?.relativePath,
           reference.range(of: #"^snap-[a-f0-9-]{36}\.[a-z0-9]{1,8}$"#, options: .regularExpression) != nil,
           let current = try store.loadSpaceDocument(spaceId: spaceId) {
            let references = current.items.filter { !$0.deleted && $0.file?.relativePath == reference }.count
            let snapshotStore = try SharedSpaceSnapshotStore(directoryURL: store.rootDirectory.appendingPathComponent("snapshots", isDirectory: true))
            try snapshotStore.release(reference, remainingReferences: references)
        }
        reloadFromStore(nowMs: nowMs)
    }

    @discardableResult
    func rotateInvite(
        spaceId: String,
        originURL: URL = P2PShareConstants.defaultBaseURL,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpaceInviteLink {
        let (_, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        guard hosts[spaceId] == nil else { throw SharedSpaceHostSession.Failure.invalidMessage }
        let link = try access.rotateInvite(
            spaceId: spaceId,
            actorDeviceId: identity.deviceId,
            originURL: originURL,
            nowMs: nowMs
        )
        activeInviteLinks[spaceId] = link
        reloadFromStore(nowMs: nowMs)
        return link
    }

    func revokeInvite(
        spaceId: String,
        inviteId: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws {
        let (_, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        try access.revokeInvite(
            spaceId: spaceId,
            inviteId: inviteId,
            actorDeviceId: identity.deviceId,
            nowMs: nowMs
        )
        if activeInviteLinks[spaceId]?.inviteId == inviteId {
            activeInviteLinks.removeValue(forKey: spaceId)
        }
        reloadFromStore(nowMs: nowMs)
    }

    @discardableResult
    func approvePendingMember(
        spaceId: String,
        targetDeviceId: String,
        role: SpaceRole = .viewer,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SpaceDeviceMember {
        let (_, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        let member = try access.admitPendingMember(
            spaceId: spaceId,
            actorDeviceId: identity.deviceId,
            targetDeviceId: targetDeviceId,
            assignedRole: role,
            nowMs: nowMs
        )
        reloadFromStore(nowMs: nowMs)
        return member
    }

    func denyOrRevokeMember(
        spaceId: String,
        targetDeviceId: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws {
        let (_, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        try access.denyOrRevokeMember(
            spaceId: spaceId,
            actorDeviceId: identity.deviceId,
            targetDeviceId: targetDeviceId,
            nowMs: nowMs
        )
        reloadFromStore(nowMs: nowMs)
    }

    @discardableResult
    func changeMemberRole(
        spaceId: String,
        targetDeviceId: String,
        newRole: SpaceRole,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SpaceDeviceMember {
        let (_, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        let member = try access.changeMemberRole(
            spaceId: spaceId,
            actorDeviceId: identity.deviceId,
            targetDeviceId: targetDeviceId,
            newRole: newRole,
            nowMs: nowMs
        )
        reloadFromStore(nowMs: nowMs)
        return member
    }

    func leaveSpace(
        spaceId: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws {
        let (_, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        try access.leaveSpace(spaceId: spaceId, actorDeviceId: identity.deviceId, nowMs: nowMs)
        reloadFromStore(nowMs: nowMs)
    }

    @discardableResult
    func saveSpace(
        spaceId: String,
        keepDeviceIds: Set<String>? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpaceDocument {
        let (_, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        guard try keyStore.hostCredential(spaceId) == nil else { throw SharedSpaceHostSession.Failure.invalidMessage }
        if let doc = try ensureStore().loadSpaceDocument(spaceId: spaceId), doc.space.mode == .folder {
            return try access.saveSpace(spaceId: spaceId, actorDeviceId: identity.deviceId, nowMs: nowMs)
        }
        let saved = try access.saveSpace(
            spaceId: spaceId,
            actorDeviceId: identity.deviceId,
            keepDeviceIds: keepDeviceIds,
            nowMs: nowMs
        )
        activeInviteLinks.removeValue(forKey: spaceId)
        reloadFromStore(nowMs: nowMs)
        return saved
    }

    @discardableResult
    func closeSpaceForAll(
        spaceId: String,
        reason: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SpaceClosedTombstone {
        let (_, access, _, _) = try ensureEngines()
        let identity = try ensureIdentity()
        guard try keyStore.hostCredential(spaceId) == nil else { throw SharedSpaceHostSession.Failure.invalidMessage }
        let tombstone = try access.closeSpaceForAll(
            spaceId: spaceId,
            actorDeviceId: identity.deviceId,
            reason: reason,
            nowMs: nowMs
        )
        activeInviteLinks.removeValue(forKey: spaceId)
        stopHosting(spaceId: spaceId)
        if selectedSpaceId == spaceId {
            selectedSpaceId = nil
        }
        reloadFromStore(nowMs: nowMs)
        return tombstone
    }

    /// Switches List/Board view mode without modifying `space.mode` or `space.expiresAtMs`.
    func setPreferredView(spaceId: String, view: SpaceViewMode) throws {
        let store = try ensureStore()
        guard var doc = try store.loadSpaceDocument(spaceId: spaceId) else {
            throw SharedSpaceAccessError.spaceNotFound
        }
        doc.space.preferredView = view
        try store.saveSpaceDocument(doc)
        reloadFromStore()
    }

    @discardableResult
    func createNote(
        spaceId: String,
        title: String,
        noteText: String,
        parentFolderId: String? = nil,
        boardPosition: SpaceBoardPosition? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SpaceItem {
        let store = try ensureStore()
        let (_, _, sync, _) = try ensureEngines()
        let identity = try ensureIdentity()
        guard let doc = try store.loadSpaceDocument(spaceId: spaceId) else {
            throw SharedSpaceAccessError.spaceNotFound
        }
        let cleanTitle = try SharedSpaceValidator.validateTitle(title)
        try SharedSpaceValidator.validateNoteText(noteText)
        let pos = boardPosition ?? Self.defaultBoardPosition(existingCount: doc.items.filter { !$0.deleted }.count)
        let item = SpaceItem(
            itemId: "itm-\(UUID().uuidString.lowercased())",
            spaceId: spaceId,
            kind: .note,
            authorDeviceId: identity.deviceId,
            parentFolderId: parentFolderId,
            title: cleanTitle,
            noteText: noteText,
            linkURL: nil,
            file: nil,
            boardPosition: pos,
            revision: 1,
            createdAtMs: nowMs,
            updatedAtMs: nowMs,
            deleted: false
        )
        let payloadData = try JSONEncoder().encode(SharedSpaceCreateItemPayload(item: item))
        let op = try identity.signOperation(
            SpaceOperation(
                opId: "op-\(UUID().uuidString.lowercased())",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: identity.deviceId,
                baseItemRevision: 0,
                action: .createItem,
                targetItemId: item.itemId,
                accessGeneration: doc.space.accessGeneration,
                createdAtMs: nowMs,
                payloadJson: String(decoding: payloadData, as: UTF8.self),
                signatureB64: ""
            )
        )
        _ = try sync.applySignedOperation(spaceId: spaceId, operation: op, nowMs: nowMs)
        reloadFromStore(nowMs: nowMs)
        return item
    }

    func updateNote(
        spaceId: String,
        itemId: String,
        noteText: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws {
        let store = try ensureStore()
        let (_, _, sync, _) = try ensureEngines()
        let identity = try ensureIdentity()
        guard let doc = try store.loadSpaceDocument(spaceId: spaceId),
              let item = doc.items.first(where: { $0.itemId == itemId && !$0.deleted }) else {
            throw SharedSpaceSyncError.itemNotFound(itemId)
        }
        try SharedSpaceValidator.validateNoteText(noteText)
        let payloadData = try JSONEncoder().encode(SharedSpaceUpdateNotePayload(noteText: noteText))
        let op = try identity.signOperation(
            SpaceOperation(
                opId: "op-\(UUID().uuidString.lowercased())",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: identity.deviceId,
                baseItemRevision: item.revision,
                action: .updateNote,
                targetItemId: itemId,
                accessGeneration: doc.space.accessGeneration,
                createdAtMs: nowMs,
                payloadJson: String(decoding: payloadData, as: UTF8.self),
                signatureB64: ""
            )
        )
        _ = try sync.applySignedOperation(spaceId: spaceId, operation: op, nowMs: nowMs)
        reloadFromStore(nowMs: nowMs)
    }

    @discardableResult
    func createLink(
        spaceId: String,
        title: String,
        urlString: String,
        parentFolderId: String? = nil,
        boardPosition: SpaceBoardPosition? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SpaceItem {
        let store = try ensureStore()
        let (_, _, sync, _) = try ensureEngines()
        let identity = try ensureIdentity()
        guard let doc = try store.loadSpaceDocument(spaceId: spaceId) else {
            throw SharedSpaceAccessError.spaceNotFound
        }
        let validURL = try SharedSpaceValidator.validateLinkURL(urlString)
        let effectiveTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (validURL.host ?? validURL.absoluteString)
            : title
        let cleanTitle = try SharedSpaceValidator.validateTitle(effectiveTitle)
        let pos = boardPosition ?? Self.defaultBoardPosition(existingCount: doc.items.filter { !$0.deleted }.count)
        let item = SpaceItem(
            itemId: "itm-\(UUID().uuidString.lowercased())",
            spaceId: spaceId,
            kind: .link,
            authorDeviceId: identity.deviceId,
            parentFolderId: parentFolderId,
            title: cleanTitle,
            noteText: nil,
            linkURL: validURL.absoluteString,
            file: nil,
            boardPosition: pos,
            revision: 1,
            createdAtMs: nowMs,
            updatedAtMs: nowMs,
            deleted: false
        )
        let payloadData = try JSONEncoder().encode(SharedSpaceCreateItemPayload(item: item))
        let op = try identity.signOperation(
            SpaceOperation(
                opId: "op-\(UUID().uuidString.lowercased())",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: identity.deviceId,
                baseItemRevision: 0,
                action: .createItem,
                targetItemId: item.itemId,
                accessGeneration: doc.space.accessGeneration,
                createdAtMs: nowMs,
                payloadJson: String(decoding: payloadData, as: UTF8.self),
                signatureB64: ""
            )
        )
        _ = try sync.applySignedOperation(spaceId: spaceId, operation: op, nowMs: nowMs)
        reloadFromStore(nowMs: nowMs)
        return item
    }

    func moveItemOnBoard(
        spaceId: String,
        itemId: String,
        position: SpaceBoardPosition,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws {
        guard hosts[spaceId] == nil else {
            throw SharedSpaceHostSession.Failure.invalidMessage
        }
        let store = try ensureStore()
        let (_, _, sync, _) = try ensureEngines()
        let identity = try ensureIdentity()
        guard let doc = try store.loadSpaceDocument(spaceId: spaceId),
              let item = doc.items.first(where: { $0.itemId == itemId && !$0.deleted }) else {
            throw SharedSpaceSyncError.itemNotFound(itemId)
        }
        let payload = SharedSpaceMoveItemPayload(parentFolderId: nil, boardPosition: position)
        let payloadData = try JSONEncoder().encode(payload)
        let op = try identity.signOperation(
            SpaceOperation(
                opId: "op-\(UUID().uuidString.lowercased())",
                spaceId: spaceId,
                sequence: nil,
                authorDeviceId: identity.deviceId,
                baseItemRevision: item.revision,
                action: .moveItem,
                targetItemId: itemId,
                accessGeneration: doc.space.accessGeneration,
                createdAtMs: nowMs,
                payloadJson: String(decoding: payloadData, as: UTF8.self),
                signatureB64: ""
            )
        )
        _ = try sync.applySignedOperation(spaceId: spaceId, operation: op, nowMs: nowMs)
        reloadFromStore(nowMs: nowMs)
    }

    /// Apply a shared layout only to the revision displayed to the organizer.
    @discardableResult
    func arrangeCanvas(spaceId: String, expectedRevision: UInt64,
                       nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) async throws -> SharedSpaceCanvasArrangePlan {
        guard !transitions.contains(spaceId) else { throw SharedSpaceHostSession.Failure.invalidMessage }
        let plan: SharedSpaceCanvasArrangePlan
        if let host = hosts[spaceId] {
            plan = try await host.arrangeCanvas(expectedRevision: expectedRevision, nowMs: nowMs)
        } else {
            let (_, access, _, _) = try ensureEngines()
            plan = try access.arrangeCanvas(spaceId: spaceId, identity: ensureIdentity(),
                                            expectedRevision: expectedRevision, nowMs: nowMs)
        }
        reloadFromStore(nowMs: nowMs)
        return plan
    }

    func generateThumbnail(spaceId: String, itemId: String) throws -> SharedSpaceThumbnailResult? {
        let store = try ensureStore()
        let bindings = try store.loadLocalBindings(spaceId: spaceId)
        guard let binding = bindings.first(where: { $0.itemId == itemId }) else {
            return nil
        }
        let url = URL(fileURLWithPath: binding.localPath)
        return try SharedSpaceThumbnailGenerator.generateStrippedThumbnail(from: url)
    }

    static func defaultBoardPosition(existingCount: Int) -> SpaceBoardPosition {
        .grid(at: existingCount)
    }

    static func computeBoardBounds(items: [SpaceItem]) -> SharedSpaceBoardBounds? {
        let positioned = items.filter { !$0.deleted }
        guard !positioned.isEmpty else { return nil }
        var minX = Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude
        for (idx, item) in positioned.enumerated() {
            let pos = item.boardPosition ?? defaultBoardPosition(existingCount: idx)
            minX = min(minX, pos.x)
            minY = min(minY, pos.y)
            maxX = max(maxX, pos.x + pos.width)
            maxY = max(maxY, pos.y + pos.height)
        }
        return SharedSpaceBoardBounds(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
    }

    func effectiveAvailability(for item: SpaceItem, in doc: SharedSpaceDocument) -> SpaceFileAvailability {
        guard let file = item.file else {
            return .available
        }
        if item.deleted {
            return .unpublished
        }
        if let localHealth = bindingHealthByItemId[item.itemId] {
            switch localHealth {
            case .available: break
            case .volumeDisconnected: return .volumeDisconnected
            case .fileMoved: return .fileMoved
            case .versionChanged: return .versionChanged
            case .accessDenied: return .accessDenied
            }
        }
        if doc.space.state == .expired {
            return .organizerOffline
        }
        return file.availability
    }

    func sortedFilteredItems(
        spaceId: String,
        parentFolderId: String?,
        searchQuery: String = "",
        sortOrder: SharedSpaceSortOrder = .name,
        ascending: Bool = true
    ) -> [SpaceItem] {
        guard let doc = spaces.first(where: { $0.space.spaceId == spaceId }) else {
            return []
        }
        let membersById = Dictionary(uniqueKeysWithValues: doc.members.map { ($0.deviceId, $0) })
        return Self.sortAndFilterItems(
            doc.items,
            membersById: membersById,
            parentFolderId: parentFolderId,
            searchQuery: searchQuery,
            sortOrder: sortOrder,
            ascending: ascending
        )
    }

    /// Deterministic cross-platform sort & filter matching Rust `sort_and_filter_items`
    /// and TypeScript `sortAndFilterSpaceItems`: folders first, then case-folded tie-breaking.
    static func sortAndFilterItems(
        _ items: [SpaceItem],
        membersById: [String: SpaceDeviceMember],
        parentFolderId: String?,
        searchQuery: String = "",
        sortOrder: SharedSpaceSortOrder = .name,
        ascending: Bool = true
    ) -> [SpaceItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = items.filter { item in
            guard !item.deleted else { return false }
            guard item.parentFolderId == parentFolderId else { return false }
            if query.isEmpty { return true }
            if item.title.lowercased().contains(query) { return true }
            if let display = item.file?.displayName.lowercased(), display.contains(query) { return true }
            if let owner = membersById[item.authorDeviceId]?.displayName.lowercased(), owner.contains(query) {
                return true
            }
            return false
        }

        return filtered.sorted { a, b in
            let aIsFolder = a.kind == .folder
            let bIsFolder = b.kind == .folder
            if aIsFolder != bIsFolder {
                return aIsFolder && !bIsFolder
            }

            let primaryResult: ComparisonResult
            switch sortOrder {
            case .name:
                primaryResult = compareLower(a.title, b.title)
            case .size:
                let sa = a.file?.sizeBytes ?? 0
                let sb = b.file?.sizeBytes ?? 0
                primaryResult = sa < sb ? .orderedAscending : (sa > sb ? .orderedDescending : .orderedSame)
            case .updatedAt:
                primaryResult = a.updatedAtMs < b.updatedAtMs
                    ? .orderedAscending
                    : (a.updatedAtMs > b.updatedAtMs ? .orderedDescending : .orderedSame)
            case .owner:
                let oa = membersById[a.authorDeviceId]?.displayName ?? a.authorDeviceId
                let ob = membersById[b.authorDeviceId]?.displayName ?? b.authorDeviceId
                primaryResult = compareLower(oa, ob)
            }

            if primaryResult != .orderedSame {
                return ascending
                    ? (primaryResult == .orderedAscending)
                    : (primaryResult == .orderedDescending)
            }

            let titleTie = compareLower(a.title, b.title)
            if titleTie != .orderedSame {
                return titleTie == .orderedAscending
            }
            return a.itemId < b.itemId
        }
    }

    private static func compareLower(_ a: String, _ b: String) -> ComparisonResult {
        let la = a.lowercased()
        let lb = b.lowercased()
        if la < lb { return .orderedAscending }
        if la > lb { return .orderedDescending }
        return .orderedSame
    }

    private func ensureStore() throws -> SharedSpaceStore {
        if let cachedStore { return cachedStore }
        let store = try SharedSpaceStore(directoryURL: storeDirectoryURL)
        self.cachedStore = store
        return store
    }

    private func ensureIdentity() throws -> SharedSpaceDeviceIdentity {
        if let cachedIdentity { return cachedIdentity }
        let identity = try SharedSpaceDeviceIdentity.loadOrCreate(using: keyStore)
        self.cachedIdentity = identity
        return identity
    }

    private func ensureEngines() throws -> (
        SharedSpaceStore,
        SharedSpaceAccessController,
        SharedSpaceSyncEngine,
        SharedSpaceTransferEngine
    ) {
        let store = try ensureStore()
        let access = accessController ?? SharedSpaceAccessController(store: store)
        let sync = syncEngine ?? SharedSpaceSyncEngine(store: store, access: access)
        let transfer = transferEngine ?? SharedSpaceTransferEngine(store: store)
        self.accessController = access
        self.syncEngine = sync
        self.transferEngine = transfer
        return (store, access, sync, transfer)
    }
}
