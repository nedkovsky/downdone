import CryptoKit
import Foundation

enum SharedSpaceBindingHealth: String, Codable, Equatable, Sendable {
    case available
    case volumeDisconnected = "volume_disconnected"
    case fileMoved = "file_moved"
    case versionChanged = "version_changed"
    case accessDenied = "access_denied"

    var asFileAvailability: SpaceFileAvailability {
        switch self {
        case .available: return .available
        case .volumeDisconnected: return .volumeDisconnected
        case .fileMoved: return .fileMoved
        case .versionChanged: return .versionChanged
        case .accessDenied: return .accessDenied
        }
    }
}

enum SharedSpaceRelinkResult: Equatable, Sendable {
    case restored(SpaceLocalFileBinding)
    case differentContent(sizeBytes: UInt64, contentVersion: String, sha256Hex: String)
}

enum SharedSpaceTransferError: Error, Equatable, Sendable {
    case unauthorized(String)
    case itemUnavailable(SpaceFileAvailability)
    case verificationPending
    case concurrencyLimitReached
    case leaseExpiredPaused
    case revokedDuringTransfer(latencyMs: Double)
    case modifiedDuringRead
    case sha256Mismatch(expected: String, actual: String)
    case cleanRestartRequired
    case insufficientDiskSpace
    case concurrentWriterBlocked
    case unsafeDestinationPath
    case ioFailed(String)
}

struct SharedSpaceResumeCheckpoint: Codable, Equatable, Sendable {
    let spaceId: String
    let itemId: String
    let contentVersion: String
    let totalBytes: UInt64
    let receivedBytes: UInt64
    let tailSha256Hex: String

    enum CodingKeys: String, CodingKey {
        case spaceId = "space_id"
        case itemId = "item_id"
        case contentVersion = "content_version"
        case totalBytes = "total_bytes"
        case receivedBytes = "received_bytes"
        case tailSha256Hex = "tail_sha256_hex"
    }
}

struct SharedSpaceTransferMetrics: Equatable, Sendable {
    let finalURL: URL
    let totalBytes: UInt64
    let resumedFromOffset: UInt64
    let retransmittedBytes: UInt64
    let verifiedSha256Hex: String
    let revocationLatencyMs: Double?
}

struct SharedSpaceLargeOffsetCheck: Equatable, Sendable {
    let virtualSizeBytes: UInt64
    let resumeOffset: UInt64
    let remainingBytes: UInt64
    let tailWindowStart: UInt64
    let tailWindowLength: UInt64
    let nextChunkLength: Int
}

final class SharedSpaceTransferEngine: @unchecked Sendable {
    static let defaultChunkSize = 65_536
    static let tailHashLength = 65_536

    private let store: SharedSpaceStore
    private let limits: SharedSpaceLimits
    private let lock = NSLock()
    private var activeWriters: Set<String> = []
    private var activePeerTransfers: [String: Int] = [:]
    private var totalActiveTransfers: Int = 0

    init(store: SharedSpaceStore, limits: SharedSpaceLimits = .current) {
        self.store = store
        self.limits = limits
    }

    static func grantDeadline(nowMs: Int64, spaceExpiry: Int64?, limits: SharedSpaceLimits) throws -> Int64 {
        let seconds = min(limits.transferLeaseTTLSeconds, SharedSpaceLimits.current.transferLeaseTTLSeconds)
        guard nowMs >= 0, seconds > 0 else { throw SharedSpaceTransferError.leaseExpiredPaused }
        let (end, overflow) = nowMs.addingReportingOverflow(seconds * 1000)
        let deadline = min(spaceExpiry ?? .max, overflow ? .max : end)
        guard deadline > nowMs else { throw SharedSpaceTransferError.leaseExpiredPaused }
        return deadline
    }

    /// Organizer issues a short-lived signed `SpaceTransferGrant` (`<= 120s`).
    /// Applies identical checks even if the organizer is requesting or owning the file.
    func issueTransferGrant(
        spaceId: String,
        itemId: String,
        requesterDeviceId: String,
        transferId: String = "xfer-\(UUID().uuidString.lowercased())",
        organizerIdentity: SharedSpaceDeviceIdentity,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SpaceTransferGrant {
        if try store.isClosedSpace(spaceId: spaceId) {
            throw SharedSpaceTransferError.unauthorized("space_closed")
        }
        guard var doc = try store.loadSpaceDocument(spaceId: spaceId) else {
            throw SharedSpaceTransferError.unauthorized("space_not_found")
        }
        if doc.space.state == .closed {
            throw SharedSpaceTransferError.unauthorized("space_closed")
        }
        if doc.space.state == .expired || (doc.space.expiresAtMs.map { nowMs >= $0 } ?? false) {
            doc.space.state = .expired
            try store.saveSpaceDocument(doc)
            throw SharedSpaceTransferError.unauthorized("space_expired")
        }
        if doc.space.state == .paused {
            throw SharedSpaceTransferError.unauthorized("space_paused")
        }
        guard doc.space.organizerDeviceId == organizerIdentity.deviceId else {
            throw SharedSpaceTransferError.unauthorized("not_organizer")
        }

        let gen = doc.space.accessGeneration
        guard let requester = doc.members.first(where: { $0.deviceId == requesterDeviceId }),
              requester.status == .approved,
              requester.accessGeneration == gen else {
            throw SharedSpaceTransferError.unauthorized("requester_not_admitted")
        }
        guard let item = doc.items.first(where: { $0.itemId == itemId && !$0.deleted }),
              let fileMeta = item.file else {
            throw SharedSpaceTransferError.itemUnavailable(.unpublished)
        }
        guard fileMeta.availability == .available else {
            throw SharedSpaceTransferError.itemUnavailable(fileMeta.availability)
        }
        guard let owner = doc.members.first(where: { $0.deviceId == fileMeta.sourceDeviceId }),
              owner.status == .approved,
              owner.accessGeneration == gen else {
            throw SharedSpaceTransferError.unauthorized("owner_revoked")
        }

        let unsigned = SpaceTransferGrant(
            grantId: "g-\(UUID().uuidString.lowercased())",
            spaceId: spaceId,
            accessGeneration: gen,
            organizerDeviceId: organizerIdentity.deviceId,
            requesterDeviceId: requesterDeviceId,
            ownerDeviceId: fileMeta.sourceDeviceId,
            itemId: itemId,
            contentVersion: fileMeta.contentVersion,
            transferId: transferId,
            issuedAtMs: nowMs,
            expiresAtMs: try Self.grantDeadline(nowMs: nowMs, spaceExpiry: doc.space.expiresAtMs, limits: limits),
            signatureB64: ""
        )
        return try organizerIdentity.signTransferGrant(unsigned)
    }

    /// Computes and caches the SHA-256 digest on an owner's local binding so later
    /// same-size content replacement and relink checks can prove exact identity.
    @discardableResult
    func cacheBindingSha256(spaceId: String, itemId: String) throws -> SpaceLocalFileBinding {
        var bindings = try store.loadLocalBindings(spaceId: spaceId)
        guard let idx = bindings.firstIndex(where: { $0.itemId == itemId }) else {
            throw SharedSpaceTransferError.itemUnavailable(.fileMoved)
        }
        let path = bindings[idx].localPath
        guard FileManager.default.fileExists(atPath: path) else {
            throw SharedSpaceTransferError.itemUnavailable(.fileMoved)
        }
        let sha = try Self.sha256HexOfFile(at: URL(fileURLWithPath: path))
        bindings[idx].verifiedSha256Hex = sha
        try store.saveLocalBindings(bindings, spaceId: spaceId)
        return bindings[idx]
    }

    /// Read-only preparation step that evaluates effective availability without modifying the document.
    func prepareDownload(
        spaceId: String,
        itemId: String,
        requesterDeviceId: String,
        availabilityTracker: SharedSpaceFileAvailabilityTracker,
        organizerOnline: Bool? = nil,
        expectedBindingId: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SpaceFileAvailabilityResolution {
        if try store.isClosedSpace(spaceId: spaceId) {
            return SpaceFileAvailabilityResolution(
                effectiveAvailability: .accessDenied,
                verificationState: .notApplicable,
                failedHealth: nil,
                reason: .spaceClosed,
                canRequestDownload: false
            )
        }
        guard let doc = try store.loadSpaceDocument(spaceId: spaceId) else {
            throw SharedSpaceTransferError.unauthorized("space_not_found")
        }
        let index = SpaceFileCatalogIndex(document: doc, spaceClosed: false)
        return availabilityTracker.evaluate(
            itemId: itemId,
            in: index,
            requesterDeviceId: requesterDeviceId,
            organizerOnline: organizerOnline,
            expectedBindingId: expectedBindingId,
            nowMs: nowMs
        )
    }

    /// Organizer issues a short-lived signed `SpaceTransferGrant` (`<= 120s`) only when the
    /// live availability tracker confirms the specific owner session and version are verified.
    /// Never issues a grant solely on stored `availability == .available`.
    func issueVerifiedTransferGrant(
        spaceId: String,
        itemId: String,
        requesterDeviceId: String,
        availabilityTracker: SharedSpaceFileAvailabilityTracker,
        organizerOnline: Bool? = nil,
        expectedPeerKeys: [String: String] = [:],
        leaseDeadline: Int64? = nil,
        expectedBindingId: String? = nil,
        transferId: String = "xfer-\(UUID().uuidString.lowercased())",
        organizerIdentity: SharedSpaceDeviceIdentity,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SpaceTransferGrant {
        if try store.isClosedSpace(spaceId: spaceId) {
            throw SharedSpaceTransferError.unauthorized("space_closed")
        }
        guard let doc = try store.loadSpaceDocument(spaceId: spaceId) else {
            throw SharedSpaceTransferError.unauthorized("space_not_found")
        }
        let index = SpaceFileCatalogIndex(document: doc, spaceClosed: false)
        // Compare the channel keys with the same document used to authorize this signature.
        for (deviceId, key) in expectedPeerKeys {
            guard index.membersById[deviceId]?.publicKeyB64 == key else {
                throw SharedSpaceTransferError.unauthorized("peer_key_changed")
            }
        }
        let resolution = availabilityTracker.evaluate(
            itemId: itemId,
            in: index,
            requesterDeviceId: requesterDeviceId,
            organizerOnline: organizerOnline,
            expectedBindingId: expectedBindingId,
            nowMs: nowMs
        )
        guard resolution.canRequestDownload else {
            switch resolution.reason {
            case .spaceClosed:
                throw SharedSpaceTransferError.unauthorized("space_closed")
            case .spaceExpired:
                throw SharedSpaceTransferError.unauthorized("space_expired")
            case .spacePaused:
                throw SharedSpaceTransferError.unauthorized("space_paused")
            case .requesterAccessDenied:
                throw SharedSpaceTransferError.unauthorized("requester_not_admitted")
            case .ownerAccessDenied:
                throw SharedSpaceTransferError.unauthorized("owner_revoked")
            case .verificationPending:
                throw SharedSpaceTransferError.verificationPending
            case .notFileItem, .itemDeleted, .missingFileMetadata, .unpublished:
                throw SharedSpaceTransferError.itemUnavailable(.unpublished)
            case .storedUnavailable, .organizerOffline, .ownerOffline, .verificationFailed, .available:
                throw SharedSpaceTransferError.itemUnavailable(resolution.effectiveAvailability ?? .ownerOffline)
            }
        }
        guard doc.space.organizerDeviceId == organizerIdentity.deviceId else {
            throw SharedSpaceTransferError.unauthorized("not_organizer")
        }
        guard let item = index.itemsById[itemId], !item.deleted, let fileMeta = item.file else {
            throw SharedSpaceTransferError.itemUnavailable(.unpublished)
        }
        let unsigned = SpaceTransferGrant(
            grantId: "g-\(UUID().uuidString.lowercased())",
            spaceId: spaceId,
            accessGeneration: doc.space.accessGeneration,
            organizerDeviceId: organizerIdentity.deviceId,
            requesterDeviceId: requesterDeviceId,
            ownerDeviceId: fileMeta.sourceDeviceId,
            itemId: itemId,
            contentVersion: fileMeta.contentVersion,
            transferId: transferId,
            issuedAtMs: nowMs,
            expiresAtMs: try Self.grantDeadline(nowMs: nowMs, spaceExpiry: min(doc.space.expiresAtMs ?? .max, leaseDeadline ?? .max), limits: limits),
            signatureB64: ""
        )
        return try organizerIdentity.signTransferGrant(unsigned)
    }

    func verifyAndReportLocalOriginal(
        spaceId: String,
        item: SpaceItem,
        localDeviceId: String,
        binding: SpaceLocalFileBinding,
        connectionId: String,
        accessGeneration: UInt64,
        checkSequence: UInt64,
        currentVolumeId: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        fileSource: any SpaceLocalFileSource = SystemSpaceLocalFileSource()
    ) -> SpaceOwnerOriginalCheckOutcome {
        SharedSpaceOriginalVerifier.verifyOwnedOriginal(
            spaceId: spaceId,
            item: item,
            localDeviceId: localDeviceId,
            binding: binding,
            connectionId: connectionId,
            accessGeneration: accessGeneration,
            checkSequence: checkSequence,
            currentVolumeId: currentVolumeId,
            nowMs: nowMs,
            fileSource: fileSource
        )
    }

    func verifyAndReportLocalOriginalAsync(
        spaceId: String,
        item: SpaceItem,
        localDeviceId: String,
        binding: SpaceLocalFileBinding,
        connectionId: String,
        accessGeneration: UInt64,
        checkSequence: UInt64,
        currentVolumeId: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        fileSource: any SpaceLocalFileSource = SystemSpaceLocalFileSource()
    ) async -> SpaceOwnerOriginalCheckOutcome {
        await SharedSpaceOriginalVerifier.verifyOwnedOriginalAsync(
            spaceId: spaceId,
            item: item,
            localDeviceId: localDeviceId,
            binding: binding,
            connectionId: connectionId,
            accessGeneration: accessGeneration,
            checkSequence: checkSequence,
            currentVolumeId: currentVolumeId,
            nowMs: nowMs,
            fileSource: fileSource
        )
    }

    func inspectLocalBinding(
        _ binding: SpaceLocalFileBinding,
        currentVolumeId: String? = nil
    ) -> SharedSpaceBindingHealth {
        inspectLocalBinding(binding, currentVolumeId: currentVolumeId, fileSource: SystemSpaceLocalFileSource())
    }

    func inspectLocalBinding(
        _ binding: SpaceLocalFileBinding,
        currentVolumeId: String?,
        fileSource: any SpaceLocalFileSource
    ) -> SharedSpaceBindingHealth {
        SharedSpaceOriginalVerifier.inspectBinding(
            binding,
            currentVolumeId: currentVolumeId,
            fileSource: fileSource
        ).health
    }

    func relinkLocalFile(
        spaceId: String,
        itemId: String,
        candidateURL: URL,
        candidateVolumeId: String,
        candidateVolumeName: String,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> SharedSpaceRelinkResult {
        var bindings = try store.loadLocalBindings(spaceId: spaceId)
        guard let idx = bindings.firstIndex(where: { $0.itemId == itemId }) else {
            throw SharedSpaceTransferError.itemUnavailable(.fileMoved)
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: candidateURL.path) else {
            throw SharedSpaceTransferError.itemUnavailable(.fileMoved)
        }
        guard fm.isReadableFile(atPath: candidateURL.path),
              let canonical = try? SecureFiles.canonicalPath(candidateURL.path),
              let attrs = try? fm.attributesOfItem(atPath: canonical) else {
            throw SharedSpaceTransferError.itemUnavailable(.accessDenied)
        }

        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtimeMs = Int64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
        let shaHex = try Self.sha256HexOfFile(at: URL(fileURLWithPath: canonical))

        let binding = bindings[idx]
        let matches: Bool
        if let expectedSha = binding.verifiedSha256Hex {
            matches = (size == binding.expectedSizeBytes) && (expectedSha.lowercased() == shaHex.lowercased())
        } else {
            matches = (size == binding.expectedSizeBytes) && (mtimeMs == binding.expectedModifiedAtMs)
        }

        if matches {
            bindings[idx].localPath = canonical
            bindings[idx].volumeIdentifier = candidateVolumeId
            bindings[idx].volumeName = candidateVolumeName
            bindings[idx].expectedModifiedAtMs = mtimeMs
            bindings[idx].verifiedSha256Hex = shaHex
            bindings[idx].readable = true
            bindings[idx].lastCheckedAtMs = nowMs
            try store.saveLocalBindings(bindings, spaceId: spaceId)
            return .restored(bindings[idx])
        }

        return .differentContent(
            sizeBytes: size,
            contentVersion: "v2-\(size)-\(mtimeMs)",
            sha256Hex: shaHex
        )
    }

    func executeDirectTransfer(
        grant: SpaceTransferGrant,
        organizerPublicKeyB64: String,
        expectedSpaceId: String,
        expectedAccessGeneration: UInt64,
        expectedRequesterDeviceId: String? = nil,
        ownerBinding: SpaceLocalFileBinding,
        ownerCurrentVolumeId: String? = nil,
        fileMetadata: SpaceFileMetadata,
        destinationDirectory: URL,
        chunkSize: Int = SharedSpaceTransferEngine.defaultChunkSize,
        checkpointURL: URL? = nil,
        replayGuard: SharedSpaceGrantReplayGuard? = nil,
        availableDiskBytes: UInt64? = nil,
        isRevoked: () -> Bool = { false },
        nowProvider: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        interruptAfterBytes: UInt64? = nil,
        mutateSourceMidReadAfterBytes: UInt64? = nil,
        onChunkTransferred: ((UInt64, UInt64) -> Void)? = nil
    ) throws -> SharedSpaceTransferMetrics {
        let initialNow = nowProvider()
        do {
            try SharedSpaceCrypto.verifyTransferGrant(
                grant,
                organizerPublicKeyB64: organizerPublicKeyB64,
                expectedSpaceId: expectedSpaceId,
                expectedAccessGeneration: expectedAccessGeneration,
                expectedOwnerDeviceId: ownerBinding.spaceId == expectedSpaceId ? fileMetadata.sourceDeviceId : "",
                expectedRequesterDeviceId: expectedRequesterDeviceId ?? grant.requesterDeviceId,
                expectedItemId: ownerBinding.itemId,
                expectedContentVersion: fileMetadata.contentVersion,
                nowMs: initialNow,
                limits: limits
            )
        } catch let cryptoErr as SharedSpaceCryptoError {
            if cryptoErr == .expiredGrant {
                throw SharedSpaceTransferError.leaseExpiredPaused
            }
            throw SharedSpaceTransferError.unauthorized("\(cryptoErr)")
        }
        if isRevoked() {
            throw SharedSpaceTransferError.revokedDuringTransfer(latencyMs: 0)
        }
        if let replayGuard {
            do {
                try replayGuard.redeem(grant, nowMs: initialNow)
            } catch {
                throw SharedSpaceTransferError.unauthorized("grant_replay")
            }
        }

        // Concurrency caps
        try acquireTransferSlot(peerKey: grant.ownerDeviceId)
        defer { releaseTransferSlot(peerKey: grant.ownerDeviceId) }

        // Validate owner local binding & metadata consistency before reading any byte
        guard fileMetadata.availability == .available else {
            throw SharedSpaceTransferError.itemUnavailable(fileMetadata.availability)
        }
        let health = SharedSpaceOriginalVerifier.inspectBinding(
            ownerBinding,
            expectedSpaceId: expectedSpaceId,
            expectedItemId: grant.itemId,
            expectedContentVersion: fileMetadata.contentVersion,
            expectedSizeBytes: fileMetadata.sizeBytes,
            metadataSha256Hex: fileMetadata.sha256Hex,
            currentVolumeId: ownerCurrentVolumeId
        ).health
        switch health {
        case .available: break
        case .volumeDisconnected: throw SharedSpaceTransferError.itemUnavailable(.volumeDisconnected)
        case .fileMoved: throw SharedSpaceTransferError.itemUnavailable(.fileMoved)
        case .versionChanged: throw SharedSpaceTransferError.itemUnavailable(.versionChanged)
        case .accessDenied: throw SharedSpaceTransferError.itemUnavailable(.accessDenied)
        }

        // Validate safe relative path inside destinationDirectory
        do {
            try SharedSpaceValidator.validateRelativePath(fileMetadata.relativePath)
        } catch {
            throw SharedSpaceTransferError.unsafeDestinationPath
        }
        let targetFinalBase = destinationDirectory.appendingPathComponent(fileMetadata.relativePath, isDirectory: false).standardizedFileURL
        let destStd = destinationDirectory.standardizedFileURL.path
        guard targetFinalBase.path.hasPrefix(destStd + "/") else {
            throw SharedSpaceTransferError.unsafeDestinationPath
        }

        let partURL = URL(fileURLWithPath: targetFinalBase.path + ".downdone-part")
        try acquireWriterLock(path: partURL.path)
        defer { releaseWriterLock(path: partURL.path) }

        let totalBytes = fileMetadata.sizeBytes
        let fm = FileManager.default
        try fm.createDirectory(at: partURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var resumeOffset: UInt64 = 0
        if let cpURL = checkpointURL, fm.fileExists(atPath: cpURL.path), fm.fileExists(atPath: partURL.path) {
            let cpData = try Data(contentsOf: cpURL)
            let cp = try JSONDecoder().decode(SharedSpaceResumeCheckpoint.self, from: cpData)
            let partAttrs = try fm.attributesOfItem(atPath: partURL.path)
            let partSize = (partAttrs[.size] as? NSNumber)?.uint64Value ?? 0

            guard cp.spaceId == expectedSpaceId,
                  cp.itemId == grant.itemId,
                  cp.contentVersion == fileMetadata.contentVersion,
                  cp.totalBytes == totalBytes,
                  cp.receivedBytes > 0,
                  cp.receivedBytes <= partSize,
                  cp.receivedBytes <= totalBytes else {
                throw SharedSpaceTransferError.cleanRestartRequired
            }
            let tailLen = min(UInt64(Self.tailHashLength), cp.receivedBytes)
            let actualTailSha = try Self.sha256HexOfSlice(at: partURL, offset: cp.receivedBytes - tailLen, length: Int(tailLen))
            guard actualTailSha.lowercased() == cp.tailSha256Hex.lowercased() else {
                throw SharedSpaceTransferError.cleanRestartRequired
            }
            resumeOffset = cp.receivedBytes
        }

        let remainingNeeded = totalBytes >= resumeOffset ? (totalBytes - resumeOffset) : totalBytes
        if let available = availableDiskBytes, remainingNeeded > available {
            throw SharedSpaceTransferError.insufficientDiskSpace
        }
        if availableDiskBytes == nil,
           let vals = try? destinationDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let avail = vals.volumeAvailableCapacityForImportantUsage,
           avail >= 0,
           remainingNeeded > UInt64(avail) {
            throw SharedSpaceTransferError.insufficientDiskSpace
        }

        let sourceURL = URL(fileURLWithPath: ownerBinding.localPath)
        let expectedSourceSha = try Self.sha256HexOfFile(at: sourceURL)

        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        if resumeOffset > 0 {
            try reader.seek(toOffset: resumeOffset)
        }

        if !fm.fileExists(atPath: partURL.path) {
            fm.createFile(atPath: partURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let writer = try FileHandle(forUpdating: partURL)
        defer { try? writer.close() }
        try writer.truncate(atOffset: resumeOffset)
        try writer.seek(toOffset: resumeOffset)

        var cursor = resumeOffset
        var newTransferred: UInt64 = 0
        var injectedMutationDone = false

        while cursor < totalBytes {
            if isRevoked() {
                let startNs = DispatchTime.now().uptimeNanoseconds
                try writer.synchronize()
                let latencyMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
                throw SharedSpaceTransferError.revokedDuringTransfer(latencyMs: latencyMs)
            }
            if nowProvider() >= grant.expiresAtMs {
                if let cpURL = checkpointURL, cursor > 0 {
                    try saveCheckpoint(
                        spaceId: expectedSpaceId,
                        itemId: grant.itemId,
                        contentVersion: fileMetadata.contentVersion,
                        totalBytes: totalBytes,
                        receivedBytes: cursor,
                        partURL: partURL,
                        to: cpURL
                    )
                }
                throw SharedSpaceTransferError.leaseExpiredPaused
            }

            if let mutateAt = mutateSourceMidReadAfterBytes, !injectedMutationDone, newTransferred >= mutateAt {
                injectedMutationDone = true
                // Simulate owner source modification during read
                if let mutator = try? FileHandle(forUpdating: sourceURL) {
                    try? mutator.seek(toOffset: min(cursor, max(1, totalBytes) - 1))
                    try? mutator.write(contentsOf: Data([0xff]))
                    try? mutator.synchronize()
                    try? mutator.close()
                }
            }

            let toRead = Int(min(UInt64(max(1024, chunkSize)), totalBytes - cursor))
            let chunk = try reader.read(upToCount: toRead) ?? Data()
            guard chunk.count == toRead else {
                throw SharedSpaceTransferError.modifiedDuringRead
            }

            // Detect live metadata or content drift during read
            if let liveAttrs = try? fm.attributesOfItem(atPath: ownerBinding.localPath) {
                let liveSize = (liveAttrs[.size] as? NSNumber)?.uint64Value ?? 0
                if liveSize != ownerBinding.expectedSizeBytes {
                    throw SharedSpaceTransferError.modifiedDuringRead
                }
            }
            if injectedMutationDone {
                let liveSha = try Self.sha256HexOfFile(at: sourceURL)
                if liveSha != expectedSourceSha {
                    throw SharedSpaceTransferError.modifiedDuringRead
                }
            }

            try writer.write(contentsOf: chunk)
            cursor += UInt64(chunk.count)
            newTransferred += UInt64(chunk.count)
            onChunkTransferred?(cursor, totalBytes)

            if let dropAt = interruptAfterBytes, newTransferred >= dropAt, cursor < totalBytes {
                try writer.synchronize()
                if let cpURL = checkpointURL {
                    try saveCheckpoint(
                        spaceId: expectedSpaceId,
                        itemId: grant.itemId,
                        contentVersion: fileMetadata.contentVersion,
                        totalBytes: totalBytes,
                        receivedBytes: cursor,
                        partURL: partURL,
                        to: cpURL
                    )
                }
                throw SharedSpaceTransferError.ioFailed("connection_interrupted")
            }
        }

        try writer.synchronize()
        try writer.close()

        let liveEndSha = try Self.sha256HexOfFile(at: sourceURL)
        guard liveEndSha == expectedSourceSha else {
            throw SharedSpaceTransferError.modifiedDuringRead
        }
        let partFinalSha = try Self.sha256HexOfFile(at: partURL)
        guard partFinalSha.lowercased() == expectedSourceSha.lowercased() else {
            throw SharedSpaceTransferError.sha256Mismatch(expected: expectedSourceSha, actual: partFinalSha)
        }
        if let expectedMetaSha = fileMetadata.sha256Hex,
           partFinalSha.lowercased() != expectedMetaSha.lowercased() {
            throw SharedSpaceTransferError.sha256Mismatch(expected: expectedMetaSha, actual: partFinalSha)
        }

        let resolvedDest = Self.uniqueDestinationURL(for: targetFinalBase)
        try fm.moveItem(at: partURL, to: resolvedDest)
        if let cpURL = checkpointURL, fm.fileExists(atPath: cpURL.path) {
            try? fm.removeItem(at: cpURL)
        }

        return SharedSpaceTransferMetrics(
            finalURL: resolvedDest,
            totalBytes: totalBytes,
            resumedFromOffset: resumeOffset,
            retransmittedBytes: 0,
            verifiedSha256Hex: partFinalSha,
            revocationLatencyMs: nil
        )
    }

    static func verifyLargeOffset64BitMath(
        virtualSizeBytes: UInt64,
        resumeOffset: UInt64,
        chunkSize: Int = defaultChunkSize
    ) throws -> SharedSpaceLargeOffsetCheck {
        guard resumeOffset <= virtualSizeBytes else {
            throw SharedSpaceTransferError.cleanRestartRequired
        }
        let remaining = virtualSizeBytes - resumeOffset
        let tailLen = min(UInt64(tailHashLength), resumeOffset)
        let tailStart = resumeOffset - tailLen
        let nextChunk = Int(min(UInt64(chunkSize), remaining))
        return SharedSpaceLargeOffsetCheck(
            virtualSizeBytes: virtualSizeBytes,
            resumeOffset: resumeOffset,
            remainingBytes: remaining,
            tailWindowStart: tailStart,
            tailWindowLength: tailLen,
            nextChunkLength: nextChunk
        )
    }

    private func saveCheckpoint(
        spaceId: String,
        itemId: String,
        contentVersion: String,
        totalBytes: UInt64,
        receivedBytes: UInt64,
        partURL: URL,
        to checkpointURL: URL
    ) throws {
        let tailLen = min(UInt64(Self.tailHashLength), receivedBytes)
        let tailSha = try Self.sha256HexOfSlice(at: partURL, offset: receivedBytes - tailLen, length: Int(tailLen))
        let cp = SharedSpaceResumeCheckpoint(
            spaceId: spaceId,
            itemId: itemId,
            contentVersion: contentVersion,
            totalBytes: totalBytes,
            receivedBytes: receivedBytes,
            tailSha256Hex: tailSha
        )
        let data = try JSONEncoder().encode(cp)
        try SecureFiles.writePrivateAtomic(data, to: checkpointURL)
    }

    private func acquireTransferSlot(peerKey: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let peerCount = activePeerTransfers[peerKey] ?? 0
        guard peerCount < limits.maxConcurrentTransfersPerPeer,
              totalActiveTransfers < limits.maxConcurrentTransfersTotal else {
            throw SharedSpaceTransferError.concurrencyLimitReached
        }
        activePeerTransfers[peerKey] = peerCount + 1
        totalActiveTransfers += 1
    }

    private func releaseTransferSlot(peerKey: String) {
        lock.lock()
        defer { lock.unlock() }
        let peerCount = activePeerTransfers[peerKey] ?? 0
        if peerCount <= 1 {
            activePeerTransfers.removeValue(forKey: peerKey)
        } else {
            activePeerTransfers[peerKey] = peerCount - 1
        }
        if totalActiveTransfers > 0 {
            totalActiveTransfers -= 1
        }
    }

    private func acquireWriterLock(path: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !activeWriters.contains(path) else {
            throw SharedSpaceTransferError.concurrentWriterBlocked
        }
        activeWriters.insert(path)
    }

    private func releaseWriterLock(path: String) {
        lock.lock()
        defer { lock.unlock() }
        activeWriters.remove(path)
    }

    static func sha256HexOfFile(at url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let chunk = try fh.read(upToCount: 256 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return P2PCrypto.bytesToHex(Data(hasher.finalize()))
    }

    static func sha256HexOfSlice(at url: URL, offset: UInt64, length: Int) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: offset)
        var remaining = length
        var hasher = SHA256()
        while remaining > 0 {
            let step = min(remaining, 65_536)
            guard let chunk = try fh.read(upToCount: step), !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
            remaining -= chunk.count
        }
        return P2PCrypto.bytesToHex(Data(hasher.finalize()))
    }

    static func uniqueDestinationURL(for preferredURL: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: preferredURL.path) {
            return preferredURL
        }
        let dir = preferredURL.deletingLastPathComponent()
        let ext = preferredURL.pathExtension
        let stem = preferredURL.deletingPathExtension().lastPathComponent
        for n in 2...9_999 {
            let candidateName = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            let candidate = dir.appendingPathComponent(candidateName, isDirectory: false)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return dir.appendingPathComponent("\(stem)-\(UUID().uuidString.lowercased()).\(ext)", isDirectory: false)
    }
}
