import CryptoKit
import Foundation

struct LANNote: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let text: String
    let authorDeviceID: String
    let authorName: String
    let createdAtMs: Int64
}

struct LANNoteTombstone: Codable, Equatable, Sendable {
    let id: String
    let deletedAtMs: Int64
}

struct LANNotesPayload: Codable, Equatable, Sendable {
    let notes: [LANNote]
    let deleted: [LANNoteTombstone]
}

enum LANNotesError: LocalizedError, Equatable {
    case emptyNote
    case noteTooLong
    case noteLimitReached
    case invalidPayload

    var errorDescription: String? {
        switch self {
        case .emptyNote:
            L10n.t("Enter note text before posting.")
        case .noteTooLong:
            L10n.f("A note can contain up to %lld characters.", LANNotesPolicy.maxCharacters)
        case .noteLimitReached:
            L10n.f("You can keep up to %lld notes. Delete one to add another.", LANNotesPolicy.maxNotes)
        case .invalidPayload:
            L10n.t("Invalid shared notes data.")
        }
    }
}

enum LANNotesPolicy {
    static let maxNotes = 5
    static let maxMergedNotes = 20
    static let maxCharacters = 5_000
    static let maxUTF8Bytes = 20_000
    static let maxTombstones = 256
    static let maxSyncPayloadBytes = 512 * 1024

    static func normalizeAndValidateText(_ raw: String) throws -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LANNotesError.emptyNote
        }
        guard normalized.unicodeScalars.count <= maxCharacters,
              normalized.utf8.count <= maxUTF8Bytes else {
            throw LANNotesError.noteTooLong
        }
        guard !normalized.unicodeScalars.contains(where: isForbiddenNoteScalar) else {
            throw LANNotesError.invalidPayload
        }
        return normalized
    }

    static func isForbiddenNoteScalar(_ scalar: UnicodeScalar) -> Bool {
        if scalar == "\n" || scalar == "\t" { return false }
        return P2PPathPolicy.isForbiddenControlOrBiDi(scalar) ||
            CharacterSet.controlCharacters.contains(scalar)
    }

    static func normalizedNoteID(_ value: String) -> String? {
        UUID(uuidString: value)?.uuidString.lowercased()
    }

    static func isValidAuthorDeviceID(_ value: String) -> Bool {
        value == "mobile" || LANIdentity.normalizedID(value) != nil
    }

    static func validateNote(_ note: LANNote) throws -> LANNote {
        guard let id = normalizedNoteID(note.id),
              isValidAuthorDeviceID(note.authorDeviceID),
              LANIdentity.isValidName(note.authorName),
              note.createdAtMs >= 0 else {
            throw LANNotesError.invalidPayload
        }
        let text = try normalizeAndValidateText(note.text)
        let authorName = note.authorName.trimmingCharacters(in: .whitespaces)
        return LANNote(
            id: id,
            text: text,
            authorDeviceID: note.authorDeviceID == "mobile" ? "mobile" : (LANIdentity.normalizedID(note.authorDeviceID) ?? note.authorDeviceID),
            authorName: authorName,
            createdAtMs: note.createdAtMs
        )
    }

    static func validateTombstone(_ tombstone: LANNoteTombstone) throws -> LANNoteTombstone {
        guard let id = normalizedNoteID(tombstone.id), tombstone.deletedAtMs >= 0 else {
            throw LANNotesError.invalidPayload
        }
        return LANNoteTombstone(id: id, deletedAtMs: tombstone.deletedAtMs)
    }

    static func validatePayload(_ payload: LANNotesPayload) throws -> LANNotesPayload {
        guard payload.notes.count <= maxMergedNotes,
              payload.deleted.count <= maxTombstones else {
            throw LANNotesError.invalidPayload
        }
        let notes = try payload.notes.map(validateNote)
        let deleted = try payload.deleted.map(validateTombstone)
        return LANNotesPayload(notes: notes, deleted: deleted)
    }

    static func revision(for payload: LANNotesPayload) -> String {
        var canonical = Data()
        for id in payload.notes.map(\.id).sorted() {
            canonical.append(contentsOf: "N:".utf8)
            canonical.append(contentsOf: id.utf8)
            canonical.append(0x0a)
        }
        for id in payload.deleted.map(\.id).sorted() {
            canonical.append(contentsOf: "D:".utf8)
            canonical.append(contentsOf: id.utf8)
            canonical.append(0x0a)
        }
        let digest = SHA256.hash(data: canonical)
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}

struct LANNotesState: Equatable, Sendable {
    private(set) var notes: [LANNote]
    private(set) var deleted: [LANNoteTombstone]

    init(notes: [LANNote] = [], deleted: [LANNoteTombstone] = []) {
        self.notes = []
        self.deleted = []
        _ = merge(LANNotesPayload(notes: notes, deleted: deleted))
    }

    var payload: LANNotesPayload {
        LANNotesPayload(notes: notes, deleted: deleted)
    }

    var revision: String {
        LANNotesPolicy.revision(for: payload)
    }

    mutating func add(text rawText: String, authorDeviceID: String, authorName: String, nowMs: Int64? = nil) throws -> LANNote {
        guard notes.count < LANNotesPolicy.maxNotes else {
            throw LANNotesError.noteLimitReached
        }
        let text = try LANNotesPolicy.normalizeAndValidateText(rawText)
        let trimmedAuthor = authorName.trimmingCharacters(in: .whitespaces)
        let safeAuthor = LANIdentity.isValidName(trimmedAuthor) ? trimmedAuthor : L10n.t("This device")
        let safeDeviceID = LANNotesPolicy.isValidAuthorDeviceID(authorDeviceID) ? authorDeviceID : "mobile"
        let timestamp = max(0, nowMs ?? Int64(Date().timeIntervalSince1970 * 1000))
        let note = LANNote(
            id: UUID().uuidString.lowercased(),
            text: text,
            authorDeviceID: safeDeviceID,
            authorName: safeAuthor,
            createdAtMs: timestamp
        )
        _ = merge(LANNotesPayload(notes: [note], deleted: []))
        return note
    }

    @discardableResult
    mutating func delete(id rawID: String, nowMs: Int64? = nil) -> Bool {
        guard let id = LANNotesPolicy.normalizedNoteID(rawID) else { return false }
        let existed = notes.contains { $0.id == id }
        let timestamp = max(0, nowMs ?? Int64(Date().timeIntervalSince1970 * 1000))
        let changed = merge(LANNotesPayload(notes: [], deleted: [LANNoteTombstone(id: id, deletedAtMs: timestamp)]))
        return existed || changed
    }

    /// Merges remote notes and deletion tombstones deterministically without auto-evicting active notes.
    @discardableResult
    mutating func merge(_ incoming: LANNotesPayload) -> Bool {
        let previousNotes = notes
        let previousDeleted = deleted

        var tombstonesByID: [String: Int64] = [:]
        for item in deleted + incoming.deleted {
            guard let id = LANNotesPolicy.normalizedNoteID(item.id), item.deletedAtMs >= 0 else { continue }
            tombstonesByID[id] = max(tombstonesByID[id] ?? 0, item.deletedAtMs)
        }
        let sortedTombstones = tombstonesByID
            .map { LANNoteTombstone(id: $0.key, deletedAtMs: $0.value) }
            .sorted { left, right in
                if left.deletedAtMs != right.deletedAtMs { return left.deletedAtMs > right.deletedAtMs }
                return left.id < right.id
            }
            .prefix(LANNotesPolicy.maxTombstones)
        let retainedTombstones = Array(sortedTombstones)
        let deletedIDs = Set(retainedTombstones.map(\.id))

        var notesByID: [String: LANNote] = [:]
        for note in notes + incoming.notes {
            guard let valid = try? LANNotesPolicy.validateNote(note),
                  !deletedIDs.contains(valid.id) else { continue }
            if notesByID[valid.id] == nil {
                notesByID[valid.id] = valid
            }
        }

        let sortedNotes = notesByID.values.sorted { left, right in
            if left.createdAtMs != right.createdAtMs { return left.createdAtMs > right.createdAtMs }
            return left.id < right.id
        }
        // Keep all active notes up to the safety ceiling; creation itself is capped at maxNotes (5).
        notes = Array(sortedNotes.prefix(LANNotesPolicy.maxMergedNotes))
        deleted = retainedTombstones

        return notes != previousNotes || deleted != previousDeleted
    }
}

final class LANNotesStore {
    private let fileURL: URL

    init(fileURL: URL = ApplicationPaths.dataDirectory().appendingPathComponent("lan-notes.json")) {
        self.fileURL = fileURL
    }

    func load() -> LANNotesState {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(LANNotesPayload.self, from: data) else {
            return LANNotesState()
        }
        return LANNotesState(notes: payload.notes, deleted: payload.deleted)
    }

    func save(_ state: LANNotesState) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state.payload) else { return }
        try? SecureFiles.writePrivateAtomic(data, to: fileURL)
    }
}
