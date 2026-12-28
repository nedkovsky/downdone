import CoreFoundation
import Foundation

/// Session-local arbitration. Bindings are connection nonces, never peer-supplied IDs.
/// The session resolves targets from the authorized document and drains expiry
/// events before each command and at nextDeadline.
struct SpaceDrag: Sendable {
    enum Target: Equatable, Sendable {
        case card(String, parent: String?)
        case zone(String)

        var id: String {
            switch self {
            case let .card(id, _), let .zone(id): return id
            }
        }

        var kindName: String {
            switch self {
            case .card: return "card"
            case .zone: return "zone"
            }
        }

        var parentZoneID: String? {
            switch self {
            case let .card(_, parent): return parent
            case .zone: return nil
            }
        }

        var isExtended: Bool {
            switch self {
            case .card(_, parent: nil): return false
            case .card(_, parent: .some), .zone: return true
            }
        }

        var valid: Bool {
            switch self {
            case let .zone(id):
                return SpaceDrag.isValidIdentifier(id)
            case let .card(id, parent):
                return SpaceDrag.isValidIdentifier(id) && (parent == nil || SpaceDrag.isValidIdentifier(parent!))
            }
        }

        func overlaps(_ other: Target) -> Bool {
            switch (self, other) {
            case let (.card(a, _), .card(b, _)), let (.zone(a), .zone(b)): return a == b
            case let (.zone(z), .card(_, parent)), let (.card(_, parent), .zone(z)): return z == parent
            }
        }
    }

    struct Lease: Equatable, Sendable {
        let binding: String
        let token: UInt64
        let target: Target
        let version: String
        fileprivate(set) var deadline: UInt64
        fileprivate(set) var sequence: UInt64 = 0
        fileprivate(set) var preview: SpaceCursor.Point?
    }

    enum Finish: Equatable, Sendable {
        case ignored
        case rollback(Lease)
        case commit(Lease, SpaceCursor.Point)
    }

    static func isValidIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        for scalar in value.unicodeScalars {
            if scalar == "|" || scalar == "\0" || scalar.value < 0x20 || scalar.value == 0x7f {
                return false
            }
        }
        return true
    }

    static func parseCounter(_ raw: String) -> UInt64? {
        guard let value = UInt64(raw), (1...SpaceCursor.maxCounter).contains(value),
              String(value) == raw else { return nil }
        return value
    }

    static func parseRevision(_ raw: String, minimum: UInt64 = 0) -> UInt64? {
        guard let value = UInt64(raw), value >= minimum, String(value) == raw else { return nil }
        return value
    }

    static func parsePositiveVersion(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, let value = Int(exactly: number.doubleValue),
              value > 0 else { return nil }
        return value
    }

    /// Compute child world coordinates from confirmed positions plus the zone preview origin,
    /// avoiding incremental error accumulation across preview frames.
    static func childDisplayPosition(
        confirmedChild: SpaceCursor.Point,
        confirmedZone: SpaceCursor.Point,
        previewZone: SpaceCursor.Point
    ) -> SpaceCursor.Point {
        SpaceCursor.Point(
            x: previewZone.x + (confirmedChild.x - confirmedZone.x),
            y: previewZone.y + (confirmedChild.y - confirmedZone.y)
        )
    }

    private static func decodeObject(_ data: Data) -> [String: Any]? {
        guard data.count <= SpaceCursor.maxBytes,
              data.first(where: { ![9, 10, 13, 32].contains($0) }) == 123,
              !data.contains(0), String(data: data, encoding: .utf8) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func encodeObject(_ object: [String: Any]) -> Data? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]),
              data.count <= SpaceCursor.maxBytes else { return nil }
        return data
    }

    struct SubscribeRequest: Equatable, Sendable {
        let zoneDragVersion: Int?

        func encoded() -> Data? {
            var object: [String: Any] = ["type": "SPACE_DRAG_SUBSCRIBE"]
            if let zoneDragVersion {
                guard zoneDragVersion == 1 else { return nil }
                object["zone_drag_version"] = zoneDragVersion
            }
            return SpaceDrag.encodeObject(object)
        }

        static func decode(_ data: Data) -> SubscribeRequest? {
            guard let object = SpaceDrag.decodeObject(data) else { return nil }
            return decode(object)
        }

        static func decode(_ object: [String: Any]) -> SubscribeRequest? {
            guard object["type"] as? String == "SPACE_DRAG_SUBSCRIBE" else { return nil }
            if object.count == 1 {
                return SubscribeRequest(zoneDragVersion: nil)
            }
            guard object.count == 2,
                  let version = SpaceDrag.parsePositiveVersion(object["zone_drag_version"]),
                  version == 1 else { return nil }
            return SubscribeRequest(zoneDragVersion: version)
        }
    }

    struct BeginRequest: Equatable, Sendable {
        let target: Target
        let revision: String
        let parentRevision: String?

        func encoded() -> Data? {
            guard target.valid else { return nil }
            switch target {
            case let .card(id, parent: nil):
                guard parentRevision == nil, SpaceDrag.parseRevision(revision, minimum: 0) != nil else { return nil }
                return SpaceDrag.encodeObject([
                    "type": "SPACE_DRAG_BEGIN",
                    "item_id": id,
                    "revision": revision,
                ])
            case let .zone(id):
                guard parentRevision == nil, SpaceDrag.parseRevision(revision, minimum: 1) != nil else { return nil }
                return SpaceDrag.encodeObject([
                    "type": "SPACE_DRAG_BEGIN",
                    "target_kind": "zone",
                    "target_id": id,
                    "revision": revision,
                ])
            case let .card(id, parent: .some(zoneID)):
                guard SpaceDrag.parseRevision(revision, minimum: 0) != nil,
                      let parentRevision, SpaceDrag.parseRevision(parentRevision, minimum: 1) != nil else { return nil }
                return SpaceDrag.encodeObject([
                    "type": "SPACE_DRAG_BEGIN",
                    "target_kind": "card",
                    "target_id": id,
                    "revision": revision,
                    "zone_id": zoneID,
                    "zone_revision": parentRevision,
                ])
            }
        }

        static func decode(_ data: Data, allowExtended: Bool) -> BeginRequest? {
            guard let object = SpaceDrag.decodeObject(data) else { return nil }
            return decode(object, allowExtended: allowExtended)
        }

        static func decode(_ object: [String: Any], allowExtended: Bool) -> BeginRequest? {
            guard object["type"] as? String == "SPACE_DRAG_BEGIN",
                  let revision = object["revision"] as? String else { return nil }
            if object["item_id"] != nil {
                guard object.count == 3,
                      let itemID = object["item_id"] as? String,
                      SpaceDrag.isValidIdentifier(itemID),
                      SpaceDrag.parseRevision(revision, minimum: 0) != nil else { return nil }
                return BeginRequest(target: .card(itemID, parent: nil), revision: revision, parentRevision: nil)
            }
            guard allowExtended,
                  let kind = object["target_kind"] as? String,
                  let targetID = object["target_id"] as? String,
                  SpaceDrag.isValidIdentifier(targetID) else { return nil }
            if kind == "zone" {
                guard object.count == 4,
                      SpaceDrag.parseRevision(revision, minimum: 1) != nil else { return nil }
                return BeginRequest(target: .zone(targetID), revision: revision, parentRevision: nil)
            }
            if kind == "card" {
                guard object.count == 6,
                      let zoneID = object["zone_id"] as? String,
                      SpaceDrag.isValidIdentifier(zoneID),
                      let zoneRevision = object["zone_revision"] as? String,
                      SpaceDrag.parseRevision(revision, minimum: 0) != nil,
                      SpaceDrag.parseRevision(zoneRevision, minimum: 1) != nil else { return nil }
                return BeginRequest(
                    target: .card(targetID, parent: zoneID),
                    revision: revision,
                    parentRevision: zoneRevision
                )
            }
            return nil
        }
    }

    struct EventFrame: Equatable, Sendable {
        let status: String
        let target: Target
        let peerID: String
        let token: UInt64

        func encoded() -> Data? {
            guard ["granted", "released", "denied"].contains(status),
                  target.valid, SpaceDrag.isValidIdentifier(peerID) else { return nil }
            if status == "denied" {
                guard token == 0 else { return nil }
            } else {
                guard (1...SpaceCursor.maxCounter).contains(token) else { return nil }
            }
            var object: [String: Any] = [
                "type": "SPACE_DRAG_EVENT",
                "status": status,
                "peer_id": peerID,
                "token": String(token),
            ]
            switch target {
            case let .card(id, parent: nil):
                object["item_id"] = id
            case let .zone(id):
                object["target_kind"] = "zone"
                object["target_id"] = id
            case let .card(id, parent: .some(zoneID)):
                object["target_kind"] = "card"
                object["target_id"] = id
                object["zone_id"] = zoneID
            }
            return SpaceDrag.encodeObject(object)
        }

        static func decode(_ data: Data, allowExtended: Bool) -> EventFrame? {
            guard let object = SpaceDrag.decodeObject(data) else { return nil }
            return decode(object, allowExtended: allowExtended)
        }

        static func decode(_ object: [String: Any], allowExtended: Bool) -> EventFrame? {
            guard object["type"] as? String == "SPACE_DRAG_EVENT",
                  let status = object["status"] as? String,
                  ["granted", "released", "denied"].contains(status),
                  let peerID = object["peer_id"] as? String,
                  SpaceDrag.isValidIdentifier(peerID),
                  let rawToken = object["token"] as? String else { return nil }
            let token: UInt64
            if status == "denied" {
                guard rawToken == "0" else { return nil }
                token = 0
            } else {
                guard let parsed = SpaceDrag.parseCounter(rawToken) else { return nil }
                token = parsed
            }
            if object["item_id"] != nil {
                guard object.count == 5,
                      let itemID = object["item_id"] as? String,
                      SpaceDrag.isValidIdentifier(itemID) else { return nil }
                return EventFrame(status: status, target: .card(itemID, parent: nil), peerID: peerID, token: token)
            }
            guard allowExtended,
                  let kind = object["target_kind"] as? String,
                  let targetID = object["target_id"] as? String,
                  SpaceDrag.isValidIdentifier(targetID) else { return nil }
            if kind == "zone" {
                guard object.count == 6 else { return nil }
                return EventFrame(status: status, target: .zone(targetID), peerID: peerID, token: token)
            }
            if kind == "card" {
                guard object.count == 7,
                      let zoneID = object["zone_id"] as? String,
                      SpaceDrag.isValidIdentifier(zoneID) else { return nil }
                return EventFrame(
                    status: status,
                    target: .card(targetID, parent: zoneID),
                    peerID: peerID,
                    token: token
                )
            }
            return nil
        }
    }

    struct PreviewFrame: Equatable, Sendable {
        let token: UInt64
        let sequence: UInt64
        let point: SpaceCursor.Point

        func encoded() -> Data? {
            guard (1...SpaceCursor.maxCounter).contains(token),
                  (1...SpaceCursor.maxCounter).contains(sequence),
                  point.valid else { return nil }
            return SpaceDrag.encodeObject([
                "type": "SPACE_DRAG_PREVIEW",
                "token": String(token),
                "seq": String(sequence),
                "x": String(point.x),
                "y": String(point.y),
            ])
        }

        static func decode(_ data: Data) -> PreviewFrame? {
            guard data.count <= SpaceCursor.maxBytes,
                  let row = try? JSONDecoder().decode([String: String].self, from: data),
                  row.count == 5,
                  row["type"] == "SPACE_DRAG_PREVIEW",
                  let rawToken = row["token"], let token = SpaceDrag.parseCounter(rawToken),
                  let rawSeq = row["seq"], let sequence = SpaceDrag.parseCounter(rawSeq),
                  let rawX = row["x"], let x = Double(rawX),
                  let rawY = row["y"], let y = Double(rawY) else { return nil }
            let point = SpaceCursor.Point(x: x, y: y)
            guard point.valid else { return nil }
            return PreviewFrame(token: token, sequence: sequence, point: point)
        }
    }

    struct CancelRequest: Equatable, Sendable {
        let token: UInt64

        func encoded() -> Data? {
            guard (1...SpaceCursor.maxCounter).contains(token) else { return nil }
            return SpaceDrag.encodeObject([
                "type": "SPACE_DRAG_CANCEL",
                "token": String(token),
            ])
        }

        static func decode(_ data: Data) -> CancelRequest? {
            guard let object = SpaceDrag.decodeObject(data) else { return nil }
            return decode(object)
        }

        static func decode(_ object: [String: Any]) -> CancelRequest? {
            guard object.count == 2,
                  object["type"] as? String == "SPACE_DRAG_CANCEL",
                  let rawToken = object["token"] as? String,
                  let token = SpaceDrag.parseCounter(rawToken) else { return nil }
            return CancelRequest(token: token)
        }
    }

    private var active: [String: Lease] = [:]
    private var serial: UInt64
    private static let lifetime: UInt64 = 2_000

    init(initialToken: UInt64 = 0) {
        self.serial = min(initialToken, SpaceCursor.maxCounter)
    }

    var isEmpty: Bool { active.isEmpty }
    var lastIssuedToken: UInt64 { serial }
    var activeLeases: [Lease] { Array(active.values) }
    var nextDeadline: UInt64? { active.values.map(\.deadline).min() }

    func lease(for binding: String) -> Lease? { active[binding] }
    func activeLease(for target: Target, at now: UInt64) -> Lease? {
        active.values.first { $0.target == target && now < $0.deadline }
    }
    func occupied(_ target: Target) -> Bool { active.values.contains { $0.target.overlaps(target) } }

    mutating func expire(at now: UInt64) -> [Lease] {
        let expired = active.values.filter { $0.deadline <= now }
        for lease in expired { active.removeValue(forKey: lease.binding) }
        return expired
    }

    mutating func begin(binding: String, writer: Bool, target: Target, version: String,
                        at now: UInt64, expired: inout [Lease]) -> Lease? {
        expired += expire(at: now)
        guard writer, target.valid, !binding.isEmpty, !version.isEmpty, active[binding] == nil,
              active.count < 32, serial < SpaceCursor.maxCounter, now <= UInt64.max - Self.lifetime,
              !occupied(target) else { return nil }
        serial += 1
        let lease = Lease(binding: binding, token: serial, target: target, version: version,
                          deadline: now + Self.lifetime)
        active[binding] = lease
        return lease
    }

    mutating func update(binding: String, token: UInt64, sequence: UInt64,
                         point: SpaceCursor.Point, at now: UInt64) -> Lease? {
        guard var lease = active[binding], lease.token == token, now < lease.deadline,
              sequence > lease.sequence, sequence <= SpaceCursor.maxCounter,
              point.valid, now <= UInt64.max - Self.lifetime else { return nil }
        lease.sequence = sequence
        lease.preview = point
        lease.deadline = now + Self.lifetime
        active[binding] = lease
        return lease
    }

    /// Consume once. Commit still requires the normal signed write and its version check.
    mutating func finish(binding: String, token: UInt64, target: Target, version: String,
                         point: SpaceCursor.Point, at now: UInt64) -> Finish {
        guard let lease = active[binding], lease.token == token else { return .ignored }
        active.removeValue(forKey: binding)
        guard now < lease.deadline, lease.target == target, lease.version == version,
              point.valid else { return .rollback(lease) }
        return .commit(lease, point)
    }

    mutating func cancel(binding: String) -> Lease? { active.removeValue(forKey: binding) }

    mutating func clear() -> [Lease] {
        defer { active.removeAll() }
        return Array(active.values)
    }
}
