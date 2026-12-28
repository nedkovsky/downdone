import Foundation
import CoreFoundation

/// Transient world-space coordinates. Keep each instance on its owning session actor.
/// A clock reading is local monotonic milliseconds and never crosses the wire.
enum SpaceCursor {
    static let maxBytes = 1024
    static let interval: UInt64 = 50
    static let lifetime: UInt64 = 3000
    static let maxCounter: UInt64 = 9_007_199_254_740_991
    static var now: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    struct Point: Equatable, Sendable {
        let x: Double
        let y: Double
        var valid: Bool { abs(x) <= 10_000_000 && abs(y) <= 10_000_000 }
    }

    static func smooth(from: Point, to: Point, elapsedMs: Double) -> Point {
        guard elapsedMs > 0 else { return from }
        let alpha = -expm1(-elapsedMs / 60)
        return Point(x: from.x + (to.x - from.x) * alpha,
                     y: from.y + (to.y - from.y) * alpha)
    }

    static func color(for peerID: String) -> Int {
        let hash = peerID.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return Int(hash & 7)
    }

    struct Identity: Equatable, Sendable {
        let peerID: String
        let name: String
        let color: Int
        let epoch: UInt64

        var valid: Bool {
            [peerID, name].allSatisfy {
                $0.utf8.count <= 128 && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    !$0.utf8.contains(where: { $0 < 32 })
            } && !peerID.contains("|") && !peerID.utf8.contains(127) &&
                (0...7).contains(color) && (1...maxCounter).contains(epoch)
        }
    }

    struct Frame: Equatable, Sendable {
        let seq: UInt64
        let point: Point? // nil explicitly hides a cursor
        let identity: Identity? // assigned only by the host

        func encoded() -> Data? {
            guard (1...maxCounter).contains(seq), point?.valid != false, identity?.valid != false else { return nil }
            var fields: [String: Any] = ["type": "SPACE_CURSOR", "v": 1, "seq": seq]
            if let point {
                fields["x"] = point.x
                fields["y"] = point.y
            } else {
                fields["hide"] = true
            }
            if let identity {
                fields["peer_id"] = identity.peerID
                fields["name"] = identity.name
                fields["color"] = identity.color
                fields["epoch"] = identity.epoch
            }
            guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes]),
                  data.count <= maxBytes else { return nil }
            return data
        }

        static func decode(_ data: Data, fromHost: Bool) -> Frame? {
            guard data.count <= maxBytes, data.first(where: { ![9, 10, 13, 32].contains($0) }) == 123,
                  !data.contains(0), String(data: data, encoding: .utf8) != nil,
                  let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  fields["type"] as? String == "SPACE_CURSOR" else { return nil }
            func number(_ key: String) -> Double? {
                guard let n = fields[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      n.doubleValue.isFinite else { return nil }
                return n.doubleValue
            }
            func counter(_ key: String) -> UInt64? {
                guard let value = number(key), let n = UInt64(exactly: value),
                      (1...maxCounter).contains(n) else { return nil }
                return n
            }
            guard number("v") == 1, let seq = counter("seq") else { return nil }
            let identity: Identity?
            if fromHost {
                guard let peer = fields["peer_id"] as? String, let name = fields["name"] as? String,
                      let value = number("color"), let color = Int(exactly: value),
                      let epoch = counter("epoch") else { return nil }
                let author = Identity(peerID: peer, name: name, color: color, epoch: epoch)
                guard author.valid else { return nil }
                identity = author
            } else {
                identity = nil
            }
            // Every required key must be present, so the exact count also rejects extra fields.
            let base = fromHost ? 7 : 3
            if let hide = fields["hide"] as? NSNumber {
                guard fields.count == base + 1, CFGetTypeID(hide) == CFBooleanGetTypeID(), hide.boolValue else { return nil }
                return Frame(seq: seq, point: nil, identity: identity)
            }
            guard fields.count == base + 2, let x = number("x"), let y = number("y") else { return nil }
            let point = Point(x: x, y: y)
            guard point.valid else { return nil }
            return Frame(seq: seq, point: point, identity: identity)
        }
    }

    /// One replaceable sample per connection. Schedule a one-shot flush only for nextDeadline.
    struct Publisher: Sendable {
        private var seq: UInt64 = 0
        private var pending: Frame?
        private var queuedAt: UInt64 = 0
        private var lastSent: UInt64?
        var nextDeadline: UInt64? {
            guard pending != nil else { return nil }
            return lastSent.map { $0 + interval } ?? queuedAt
        }
        mutating func discardPending() { pending = nil }
        mutating func offer(_ point: Point?, at time: UInt64) {
            guard point?.valid != false, seq < maxCounter else { return }
            seq += 1
            pending = Frame(seq: seq, point: point, identity: nil)
            queuedAt = time
        }
        mutating func take(at time: UInt64) -> Frame? {
            guard let nextDeadline, time >= nextDeadline, time >= queuedAt else { return nil }
            defer { pending = nil }
            guard time - queuedAt < lifetime else { return nil }
            lastSent = time
            return pending
        }
    }

    /// An opaque connection handle must be kept by the verified channel, never read from a guest.
    struct Binding: Hashable, Sendable {
        let peerID: String
        fileprivate let epoch: UInt64
    }

    struct Delivery: Sendable {
        let frame: Frame
        let recipients: [Binding]
    }

    /// Create one relay per host session. Only call admit after verified v2 negotiation and
    /// complete subscription. Revoke bindings on lifecycle changes before further delivery.
    struct Relay: Sendable {
        private struct Peer: Sendable {
            let binding: Binding
            let identity: Identity
            let canWrite: Bool
            var lastSeq: UInt64 = 0
            var sender = Publisher()
        }
        private var peers: [String: Peer] = [:]
        private var epoch: UInt64 = 0
        private var room: String?
        private var generation: UInt64?
        private var expiresAt: UInt64?

        mutating func activate(room: String, generation: UInt64, expiresAt: UInt64? = nil) {
            if self.room != room || self.generation != generation { clear() }
            self.room = room
            self.generation = generation
            self.expiresAt = expiresAt
        }

        mutating func clear() {
            room = nil
            generation = nil
            expiresAt = nil
            peers.removeAll()
        }

        mutating func admit(peerID: String, name: String, canWrite: Bool,
                            room: String, generation: UInt64) -> Binding? {
            guard self.room == room, self.generation == generation, epoch < maxCounter,
                  peers.count < 32 || peers[peerID] != nil else { return nil }
            epoch += 1
            let identity = Identity(peerID: peerID, name: name, color: color(for: peerID), epoch: epoch)
            guard identity.valid else { return nil }
            let binding = Binding(peerID: peerID, epoch: epoch)
            peers[peerID] = Peer(binding: binding, identity: identity, canWrite: canWrite)
            return binding
        }

        func active(_ binding: Binding) -> Bool { peers[binding.peerID]?.binding == binding }

        @discardableResult
        mutating func revoke(_ binding: Binding) -> Delivery? {
            guard active(binding), let peer = peers.removeValue(forKey: binding.peerID), peer.canWrite else { return nil }
            // A terminal hide supersedes any samples already in flight for this epoch.
            return delivery(peer, seq: maxCounter, point: nil)
        }

        private func delivery(_ peer: Peer, seq: UInt64, point: Point?) -> Delivery {
            Delivery(frame: Frame(seq: seq, point: point, identity: peer.identity),
                     recipients: peers.values.compactMap { $0.binding == peer.binding ? nil : $0.binding })
        }

        private mutating func live(at time: UInt64) -> Bool {
            if let expiresAt, time >= expiresAt { clear() }
            return room != nil
        }

        mutating func receive(_ data: Data, from binding: Binding, at time: UInt64) -> Delivery? {
            guard live(at: time), var peer = peers[binding.peerID], peer.binding == binding,
                  peer.canWrite, let frame = Frame.decode(data, fromHost: false), frame.seq > peer.lastSeq else { return nil }
            peer.lastSeq = frame.seq
            peer.sender.offer(frame.point, at: time)
            let sample = peer.sender.take(at: time)
            peers[binding.peerID] = peer
            guard let sample else { return nil }
            return delivery(peer, seq: sample.seq, point: sample.point)
        }

        var nextDeadline: UInt64? { peers.values.compactMap { $0.sender.nextDeadline }.min() }

        mutating func flush(at time: UInt64) -> [Delivery] {
            guard live(at: time) else { return [] }
            var output: [Delivery] = []
            for id in Array(peers.keys) {
                guard let sample = peers[id]?.sender.take(at: time), let peer = peers[id] else { continue }
                output.append(delivery(peer, seq: sample.seq, point: sample.point))
            }
            return output
        }
    }

    /// Keep high water marks across hides and inactivity until the host connection changes.
    struct Receiver: Sendable {
        private struct State: Sendable {
            let identity: Identity
            let seq: UInt64
            var visibleUntil: UInt64?
        }
        private var states: [String: State] = [:]
        var nextDeadline: UInt64? { states.values.compactMap(\.visibleUntil).min() }

        mutating func receive(_ data: Data, selfID: String, at time: UInt64) -> Frame? {
            guard let frame = Frame.decode(data, fromHost: true), let author = frame.identity,
                  author.peerID != selfID else { return nil }
            if let old = states[author.peerID] {
                // A revoke can tie the last representable position exactly once.
                let terminalHide = frame.seq == maxCounter && frame.point == nil && old.visibleUntil != nil
                guard author.epoch > old.identity.epoch ||
                      (author == old.identity && (frame.seq > old.seq || terminalHide)) else { return nil }
            } else if states.count >= 1024 {
                return nil
            }
            states[author.peerID] = State(identity: author, seq: frame.seq,
                                           visibleUntil: frame.point == nil ? nil : time + lifetime)
            return frame
        }

        mutating func expire(at time: UInt64) -> [String] {
            let expired = states.compactMap { id, state in
                state.visibleUntil.map { $0 <= time } == true ? id : nil
            }
            for id in expired { states[id]?.visibleUntil = nil }
            return expired
        }
    }
}
