/// Session-local arbitration. Bindings are connection nonces, never peer-supplied IDs.
/// The session resolves targets from the authorized document and drains expiry
/// events before each command and at nextDeadline.
struct SpaceDrag: Sendable {
    enum Target: Equatable, Sendable {
        case card(String, parent: String?)
        case zone(String)

        var valid: Bool {
            switch self {
            case let .zone(id): return !id.isEmpty
            case let .card(id, parent): return !id.isEmpty && parent != ""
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

    private var active: [String: Lease] = [:]
    private var serial: UInt64 = 0
    private static let lifetime: UInt64 = 2_000
    var nextDeadline: UInt64? { active.values.map(\.deadline).min() }

    func lease(for binding: String) -> Lease? { active[binding] }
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
