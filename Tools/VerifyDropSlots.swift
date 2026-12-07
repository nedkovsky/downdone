import Foundation

/// Autonomous checks for the Share drop zone recipient slots.
@main
struct VerifyDropSlots {
    static func main() {
        let checks: [(String, () throws -> Void)] = [
            ("initial devices keep connection order", verifyInitialOrder),
            ("disconnect outside a drag closes the gap in order", verifyCompaction),
            ("new device is appended at the end", verifyAppend),
            ("disconnect during a drag keeps a ghost in place", verifyGhost),
            ("new device during a drag takes the first ghost slot", verifyGhostReuse),
            ("reconnect during a drag revives its own ghost", verifyRevive),
            ("releasing ghosts closes the gaps", verifyRelease),
            ("no devices leaves an empty row", verifyEmpty),
            ("renamed device updates its tile in place", verifyRename),
        ]
        var failed = 0
        for (name, check) in checks {
            do {
                try check()
                print("PASS: \(name)")
            } catch {
                failed += 1
                print("FAIL: \(name) — \(error)")
            }
        }
        if failed > 0 {
            print("\(failed) check(s) failed")
            exit(1)
        }
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    static func info(_ id: String, _ name: String? = nil) -> DropRecipientInfo {
        DropRecipientInfo(id: id, name: name ?? id.uppercased(), kind: id == "mobile" ? .phone : .computer)
    }

    static func layout(_ slots: DropRecipientSlots) -> [String] {
        slots.slots.map { $0.isGhost ? "~\($0.id)" : $0.id }
    }

    static func expect(_ slots: DropRecipientSlots, _ expected: [String], file: StaticString = #file, line: UInt = #line) throws {
        let actual = layout(slots)
        guard actual == expected else {
            throw Failure(description: "line \(line): expected \(expected), got \(actual)")
        }
    }

    static func make(_ ids: [String]) -> DropRecipientSlots {
        var slots = DropRecipientSlots()
        slots.update(present: ids.map { info($0) }, freezeDepartures: false)
        return slots
    }

    static func verifyInitialOrder() throws {
        try expect(make(["a", "b", "c"]), ["a", "b", "c"])
    }

    static func verifyCompaction() throws {
        var slots = make(["a", "b", "c"])
        slots.update(present: [info("c"), info("a")], freezeDepartures: false)
        try expect(slots, ["a", "c"])
    }

    static func verifyAppend() throws {
        var slots = make(["a", "b"])
        slots.update(present: [info("d"), info("a"), info("b")], freezeDepartures: false)
        try expect(slots, ["a", "b", "d"])
    }

    static func verifyGhost() throws {
        var slots = make(["a", "b", "c"])
        slots.update(present: [info("a"), info("c")], freezeDepartures: true)
        try expect(slots, ["a", "~b", "c"])
        guard slots.slot(withID: "b")?.info.name == "B" else {
            throw Failure(description: "ghost must keep its last known name")
        }
    }

    static func verifyGhostReuse() throws {
        var slots = make(["a", "b", "c", "d"])
        slots.update(present: [info("a"), info("d")], freezeDepartures: true)
        try expect(slots, ["a", "~b", "~c", "d"])
        slots.update(present: [info("a"), info("d"), info("e")], freezeDepartures: true)
        try expect(slots, ["a", "e", "~c", "d"])
        slots.update(present: [info("a"), info("d"), info("e"), info("f"), info("g")], freezeDepartures: true)
        try expect(slots, ["a", "e", "f", "d", "g"])
    }

    static func verifyRevive() throws {
        var slots = make(["a", "b", "c"])
        slots.update(present: [info("a"), info("c")], freezeDepartures: true)
        slots.update(present: [info("a"), info("b"), info("c")], freezeDepartures: true)
        try expect(slots, ["a", "b", "c"])
    }

    static func verifyRelease() throws {
        var slots = make(["a", "b", "c"])
        slots.update(present: [info("c")], freezeDepartures: true)
        try expect(slots, ["~a", "~b", "c"])
        slots.releaseGhosts()
        try expect(slots, ["c"])
        slots.update(present: [], freezeDepartures: false)
        guard slots.isEmpty else { throw Failure(description: "slots must be empty") }
    }

    static func verifyEmpty() throws {
        var slots = make(["a"])
        slots.update(present: [], freezeDepartures: true)
        try expect(slots, ["~a"])
        slots.update(present: [], freezeDepartures: false)
        try expect(slots, [])
        guard make([]).isEmpty else { throw Failure(description: "no devices must yield no slots") }
    }

    static func verifyRename() throws {
        var slots = make(["a", "b"])
        slots.update(present: [info("a"), info("b", "Office Mac")], freezeDepartures: false)
        try expect(slots, ["a", "b"])
        guard slots.slot(withID: "b")?.info.name == "Office Mac" else {
            throw Failure(description: "rename must update the tile")
        }
    }
}
