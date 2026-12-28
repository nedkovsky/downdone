import Foundation

@main
struct VerifySpaceCursor {
    typealias Cursor = SpaceCursor

    static func main() throws {
        let file = URL(fileURLWithPath: "fixtures/stage7/space-cursor-vectors.json")
        let vectors = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [[String: Any]]
        precondition(!vectors.isEmpty)
        for vector in vectors {
            let data = try JSONSerialization.data(withJSONObject: vector["frame"]!)
            for host in [false, true] {
                let parsed = Cursor.Frame.decode(data, fromHost: host)
                precondition((parsed != nil) == (vector[host ? "hostValid" : "guestValid"] as! Bool),
                             vector["label"] as! String)
                if let parsed {
                    precondition(Cursor.Frame.decode(parsed.encoded()!, fromHost: host) == parsed)
                }
            }
        }
        print("PASS: \(vectors.count) portable cursor vectors in both directions")
        let p = Cursor.Point(x: 9, y: -3)
        let q = Cursor.Point(x: 12, y: 0)
        let halfway = Cursor.smooth(from: p, to: q, elapsedMs: 60 * log(2.0))
        precondition(abs(halfway.x - 10.5) < 1e-9 && abs(halfway.y + 1.5) < 1e-9)
        precondition(Cursor.smooth(from: p, to: q, elapsedMs: 0) == p)
        precondition(Cursor.Frame(seq: 1, point: .init(x: .nan, y: 0), identity: nil).encoded() == nil)
        let sample = Cursor.Frame(seq: 1, point: p, identity: nil).encoded()!
        precondition(Cursor.Frame.decode(sample + Data(repeating: 32, count: 1025), fromHost: false) == nil)
        var source = Cursor.Publisher()
        var sent = 0
        for tick in UInt64(0)..<1000 {
            source.offer(.init(x: Double(tick), y: 1), at: tick)
            if let frame = source.take(at: tick) {
                sent += 1
                precondition(frame.point?.x == Double(tick))
            }
        }
        precondition(sent == 20 && source.nextDeadline == 1000)
        precondition(source.take(at: 1000)?.point?.x == 999 && source.nextDeadline == nil)
        source.offer(p, at: 1001)
        precondition(source.take(at: 4001) == nil && source.nextDeadline == nil)
        print("PASS: 20 Hz, latest-only coalescing, stale queue, smoothing and byte limit")

        var hub = Cursor.Relay()
        hub.activate(room: "r", generation: 42, expiresAt: 9999)
        precondition(hub.admit(peerID: "a", name: "A", canWrite: true, room: "x", generation: 42) == nil)
        precondition(hub.admit(peerID: "a", name: "A", canWrite: true, room: "r", generation: 41) == nil)
        let a = hub.admit(peerID: "a", name: "A", canWrite: true, room: "r", generation: 42)!
        let b = hub.admit(peerID: "b", name: "B", canWrite: false, room: "r", generation: 42)!
        precondition(hub.receive(sample, from: b, at: 0) == nil)
        let one = hub.receive(sample, from: a, at: 0)!
        precondition(one.recipients == [b] && one.frame.identity?.name == "A")
        precondition(one.frame.identity?.color == 4)
        precondition(hub.receive(sample, from: a, at: 10) == nil && hub.nextDeadline == nil)
        precondition(hub.receive(one.frame.encoded()!, from: a, at: 11) == nil)
        for n in UInt64(2)...100 {
            let data = Cursor.Frame(seq: n, point: .init(x: Double(n), y: 0), identity: nil).encoded()!
            precondition(hub.receive(data, from: a, at: 20) == nil)
        }
        precondition(hub.nextDeadline == 50 && hub.flush(at: 49).isEmpty)
        let two = hub.flush(at: 50)
        precondition(two.count == 1 && two.first?.frame.point?.x == 100 && hub.nextDeadline == nil)
        var viewer = Cursor.Receiver()
        let original = one.frame.encoded()!
        precondition(viewer.receive(original, selfID: "a", at: 0) == nil)
        precondition(viewer.receive(original, selfID: "b", at: 0) == one.frame)
        precondition(viewer.receive(two[0].frame.encoded()!, selfID: "b", at: 50) != nil)
        precondition(viewer.receive(original, selfID: "b", at: 55) == nil)
        precondition(viewer.expire(at: 3049).isEmpty && viewer.nextDeadline == 3050)
        precondition(viewer.expire(at: 3050) == ["a"] && viewer.nextDeadline == nil)
        precondition(viewer.receive(original, selfID: "b", at: 3100) == nil)
        let newer = hub.admit(peerID: "a", name: "A2", canWrite: true, room: "r", generation: 42)!
        precondition(hub.receive(sample, from: a, at: 3200) == nil && hub.revoke(a) == nil)
        let third = hub.receive(sample, from: newer, at: 3201)!
        precondition(viewer.receive(third.frame.encoded()!, selfID: "b", at: 3202)?.identity?.name == "A2")
        precondition(viewer.receive(original, selfID: "b", at: 3203) == nil)
        let hide = Cursor.Frame(seq: 2, point: nil, identity: nil).encoded()!
        precondition(hub.receive(hide, from: newer, at: 3204) == nil && hub.nextDeadline != nil)
        let terminal = hub.revoke(newer)!
        precondition(viewer.receive(terminal.frame.encoded()!, selfID: "b", at: 3205) == terminal.frame)
        precondition(viewer.nextDeadline == nil && hub.flush(at: 3300).isEmpty && !hub.active(newer))
        let finalWriter = hub.admit(peerID: "a", name: "A3", canWrite: true, room: "r", generation: 42)!
        let maxPoint = Cursor.Frame(seq: Cursor.maxCounter, point: .init(x: 0, y: 1), identity: nil)
        let last = hub.receive(maxPoint.encoded()!, from: finalWriter, at: 3400)!.frame.encoded()!
        precondition(viewer.receive(last, selfID: "b", at: 3400) != nil)
        let end = hub.revoke(finalWriter)!.frame.encoded()!
        precondition(viewer.receive(end, selfID: "b", at: 3401) != nil && viewer.nextDeadline == nil)
        precondition(viewer.receive(end, selfID: "b", at: 3402) == nil)
        precondition(viewer.receive(last, selfID: "b", at: 3403) == nil)
        hub.activate(room: "r", generation: 43, expiresAt: 4000)
        precondition(!hub.active(b))
        let c = hub.admit(peerID: "c", name: "C", canWrite: true, room: "r", generation: 43)!
        precondition(hub.receive(sample, from: c, at: 4000) == nil && !hub.active(c))
        print("PASS: role, binding, source identity, rate, expiry, replay, replacement, revoke and generation")
    }
}
