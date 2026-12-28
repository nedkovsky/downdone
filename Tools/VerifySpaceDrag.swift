@main
struct VerifySpaceDrag {
    static func main() {
        var host = SpaceDrag()
        var expired: [SpaceDrag.Lease] = []
        let card = SpaceDrag.Target.card("a", parent: "z")
        let sibling = SpaceDrag.Target.card("b", parent: "z")
        let zone = SpaceDrag.Target.zone("z")
        let position = SpaceCursor.Point(x: -12.5, y: 45)
        let final = SpaceCursor.Point(x: 100, y: -50)
        func begin(_ who: String, _ target: SpaceDrag.Target, _ now: UInt64, writer: Bool = true) -> UInt64? {
            host.begin(binding: who, writer: writer, target: target, version: "1", at: now, expired: &expired)?.token
        }
        func finish(_ who: String, _ token: UInt64, _ now: UInt64, version: String = "1") -> SpaceDrag.Finish {
            host.finish(binding: who, token: token, target: card, version: version, point: final, at: now)
        }
        precondition(begin("viewer", card, 0, writer: false) == nil)
        precondition(begin("a", .zone(""), 0) == nil)
        let a = begin("a", card, 0)!
        precondition(begin("b", card, 0) == nil && begin("b", zone, 0) == nil)
        precondition(begin("a", sibling, 0) == nil && begin("b", sibling, 0) != nil)
        precondition(host.cancel(binding: "b")?.target == sibling)
        precondition(host.update(binding: "b", token: a, sequence: 1, point: position, at: 100) == nil)
        let shown = host.update(binding: "a", token: a, sequence: 4, point: position, at: 1500)!
        precondition(shown.preview == position && host.nextDeadline == 3500)
        for seq: UInt64 in [0, 3, 4, SpaceCursor.maxCounter + 1] {
            precondition(host.update(binding: "a", token: a, sequence: seq, point: final, at: 3400) == nil)
        }
        for x: Double in [.nan, .infinity, -10_000_001] {
            precondition(host.update(binding: "a", token: a, sequence: 5, point: .init(x: x, y: 0), at: 3499) == nil)
        }
        precondition(begin("b", card, 3499) == nil)
        let b = begin("b", card, 3500)!
        precondition(expired == [shown] && b != a)
        precondition(finish("a", a, 3501) == .ignored && finish("b", a, 3501) == .ignored)
        guard case .commit(let lease, let point) = finish("b", b, 3502) else { fatalError() }
        precondition(lease.token == b && point == final && finish("b", b, 3503) == .ignored)
        let c = begin("b", card, 3600)!
        guard case .rollback = finish("b", c, 3700, version: "2") else { fatalError() }
        precondition(begin("a", zone, 3800) != nil && begin("b", sibling, 3800) == nil)
        precondition(host.clear().count == 1 && host.nextDeadline == nil)
        let d = begin("a", card, 3900)!
        precondition(d > c && finish("a", a, 3900) == .ignored)
        guard case .rollback = finish("a", d, 5900) else { fatalError() }
        for i in 0..<32 { precondition(begin(String(i), .zone(String(i)), 6000) != nil) }
        precondition(begin("extra", card, 6000) == nil)
        precondition(host.expire(at: 8000).count == 32 && host.nextDeadline == nil)
        print("PASS drag arbitration, preview loss, expiry, late release, conflict, reset and capacity")
    }
}
