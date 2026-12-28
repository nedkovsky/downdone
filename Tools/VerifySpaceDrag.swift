import Foundation

@main
struct VerifySpaceDrag {
    static func main() throws {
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

        // Same-ID namespace separation: free card "same-id" and zone "same-id" do not conflict,
        // while nested card "same-id" inside zone "same-id" conflicts with zone "same-id".
        _ = host.clear()
        let sameFree = SpaceDrag.Target.card("same-id", parent: nil)
        let sameZone = SpaceDrag.Target.zone("same-id")
        let sameNested = SpaceDrag.Target.card("same-id", parent: "same-id")
        precondition(!sameFree.overlaps(sameZone) && sameNested.overlaps(sameZone))
        precondition(begin("same-1", sameFree, 5910) != nil)
        precondition(begin("same-2", sameZone, 5910) != nil)
        precondition(begin("same-3", sameNested, 5910) == nil)
        _ = host.clear()

        // Zero-drift child display coordinates derived strictly from confirmed anchor positions.
        let confirmedZone = SpaceCursor.Point(x: 100.25, y: -40.5)
        let confirmedChild = SpaceCursor.Point(x: 120.75, y: -10.25)
        for step in 1...1000 {
            let previewZone = SpaceCursor.Point(x: confirmedZone.x + Double(step) * 0.1, y: confirmedZone.y - Double(step) * 0.2)
            let derived = SpaceDrag.childDisplayPosition(confirmedChild: confirmedChild, confirmedZone: confirmedZone, previewZone: previewZone)
            precondition(derived.x == previewZone.x + (confirmedChild.x - confirmedZone.x))
            precondition(derived.y == previewZone.y + (confirmedChild.y - confirmedZone.y))
        }
        let restored = SpaceDrag.childDisplayPosition(confirmedChild: confirmedChild, confirmedZone: confirmedZone, previewZone: confirmedZone)
        precondition(restored == confirmedChild)

        for i in 0..<32 { precondition(begin(String(i), .zone(String(i)), 6000) != nil) }
        precondition(begin("extra", card, 6000) == nil)
        precondition(host.expire(at: 8000).count == 32 && host.nextDeadline == nil && host.isEmpty)

        // Portable fixture verification for zone_drag_version: 1 wire contract.
        let fixtureURL = URL(fileURLWithPath: "fixtures/stage7/space-zone-drag-vectors.json")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [String: Any]

        let subscribeVectors = root["subscribe_frames"] as! [[String: Any]]
        for vector in subscribeVectors {
            let label = vector["label"] as! String
            let valid = vector["valid"] as! Bool
            let data = try JSONSerialization.data(withJSONObject: vector["frame"]!)
            let parsed = SpaceDrag.SubscribeRequest.decode(data)
            precondition((parsed != nil) == valid, "subscribe: \(label)")
            if let parsed {
                let expected = vector["zoneDragVersion"] as? Int
                precondition(parsed.zoneDragVersion == expected, "subscribe version: \(label)")
                precondition(SpaceDrag.SubscribeRequest.decode(parsed.encoded()!) == parsed, "subscribe roundtrip: \(label)")
            }
        }

        let beginVectors = root["begin_frames"] as! [[String: Any]]
        for vector in beginVectors {
            let label = vector["label"] as! String
            let data = try JSONSerialization.data(withJSONObject: vector["frame"]!)
            let legacyParsed = SpaceDrag.BeginRequest.decode(data, allowExtended: false)
            let extParsed = SpaceDrag.BeginRequest.decode(data, allowExtended: true)
            precondition((legacyParsed != nil) == (vector["legacyValid"] as! Bool), "begin legacy: \(label)")
            precondition((extParsed != nil) == (vector["extendedValid"] as! Bool), "begin extended: \(label)")
            if let extParsed {
                precondition(extParsed.target.kindName == vector["targetKind"] as! String, "begin kind: \(label)")
                precondition(extParsed.target.id == vector["targetId"] as! String, "begin id: \(label)")
                precondition(extParsed.target.parentZoneID == (vector["zoneId"] as? String), "begin zoneId: \(label)")
                precondition(extParsed.revision == vector["revision"] as! String, "begin rev: \(label)")
                precondition(extParsed.parentRevision == (vector["zoneRevision"] as? String), "begin zoneRev: \(label)")
                precondition(SpaceDrag.BeginRequest.decode(extParsed.encoded()!, allowExtended: true) == extParsed, "begin roundtrip: \(label)")
            }
        }

        let eventVectors = root["event_frames"] as! [[String: Any]]
        for vector in eventVectors {
            let label = vector["label"] as! String
            let data = try JSONSerialization.data(withJSONObject: vector["frame"]!)
            let legacyParsed = SpaceDrag.EventFrame.decode(data, allowExtended: false)
            let extParsed = SpaceDrag.EventFrame.decode(data, allowExtended: true)
            precondition((legacyParsed != nil) == (vector["legacyValid"] as! Bool), "event legacy: \(label)")
            precondition((extParsed != nil) == (vector["extendedValid"] as! Bool), "event extended: \(label)")
            if let extParsed {
                precondition(extParsed.status == vector["status"] as! String, "event status: \(label)")
                precondition(extParsed.target.kindName == vector["targetKind"] as! String, "event kind: \(label)")
                precondition(extParsed.target.id == vector["targetId"] as! String, "event id: \(label)")
                precondition(extParsed.target.parentZoneID == (vector["zoneId"] as? String), "event zoneId: \(label)")
                precondition(extParsed.peerID == vector["peerId"] as! String, "event peerId: \(label)")
                precondition(String(extParsed.token) == vector["token"] as! String, "event token: \(label)")
                precondition(SpaceDrag.EventFrame.decode(extParsed.encoded()!, allowExtended: true) == extParsed, "event roundtrip: \(label)")
            }
        }

        let previewVectors = root["preview_frames"] as! [[String: Any]]
        for vector in previewVectors {
            let label = vector["label"] as! String
            let valid = vector["valid"] as! Bool
            let data = try JSONSerialization.data(withJSONObject: vector["frame"]!)
            let parsed = SpaceDrag.PreviewFrame.decode(data)
            precondition((parsed != nil) == valid, "preview: \(label)")
            if let parsed {
                precondition(String(parsed.token) == vector["token"] as! String, "preview token: \(label)")
                precondition(String(parsed.sequence) == vector["seq"] as! String, "preview seq: \(label)")
                precondition(parsed.point.x == (vector["x"] as! NSNumber).doubleValue, "preview x: \(label)")
                precondition(parsed.point.y == (vector["y"] as! NSNumber).doubleValue, "preview y: \(label)")
                precondition(SpaceDrag.PreviewFrame.decode(parsed.encoded()!) == parsed, "preview roundtrip: \(label)")
            }
        }

        let cancelVectors = root["cancel_frames"] as! [[String: Any]]
        for vector in cancelVectors {
            let label = vector["label"] as! String
            let valid = vector["valid"] as! Bool
            let data = try JSONSerialization.data(withJSONObject: vector["frame"]!)
            let parsed = SpaceDrag.CancelRequest.decode(data)
            precondition((parsed != nil) == valid, "cancel: \(label)")
            if let parsed {
                precondition(String(parsed.token) == vector["token"] as! String, "cancel token: \(label)")
                precondition(SpaceDrag.CancelRequest.decode(parsed.encoded()!) == parsed, "cancel roundtrip: \(label)")
            }
        }

        let envVectors = root["zone_command_envelopes"] as! [[String: Any]]
        for vector in envVectors {
            let label = vector["label"] as! String
            let env = vector["envelope"] as! [String: Any]
            let rawToken = env["drag_token"] as? String
            let valid = rawToken.flatMap(SpaceDrag.parseCounter) != nil
            precondition(valid == (vector["dragTokenValid"] as! Bool), "envelope token: \(label)")
            if valid {
                let opRaw = env["operation"] as! String
                let opObj = try JSONSerialization.jsonObject(with: Data(opRaw.utf8)) as! [String: Any]
                precondition(opObj["drag_token"] == nil, "envelope keeps drag_token outside operation: \(label)")
            }
        }

        let totalVectors = subscribeVectors.count + beginVectors.count + eventVectors.count + previewVectors.count + cancelVectors.count + envVectors.count

        // Initial token floor prevents token reuse across host session reopens.
        var reopened = SpaceDrag(initialToken: 42)
        precondition(reopened.lastIssuedToken == 42 && reopened.activeLeases.isEmpty)
        var reopenedExpired: [SpaceDrag.Lease] = []
        let nextLease = reopened.begin(binding: "local-organizer-1", writer: true, target: card,
                                       version: "1", at: 100, expired: &reopenedExpired)!
        precondition(nextLease.token == 43 && reopened.lastIssuedToken == 43)
        precondition(reopened.activeLeases.count == 1)
        precondition(reopened.activeLease(for: card, at: 100)?.token == 43)
        precondition(reopened.activeLease(for: card, at: 2100) == nil)
        precondition(reopened.activeLease(for: sibling, at: 100) == nil)
        // Old token 42 cannot finish or cancel new lease 43.
        precondition(reopened.finish(binding: "local-organizer-1", token: 42, target: card,
                                     version: "1", point: final, at: 150) == .ignored)
        precondition(reopened.activeLease(for: card, at: 150)?.token == 43)

        print("PASS drag arbitration, same-ID isolation, zero-drift preview math, expiry, capacity, token floor and \(totalVectors) portable wire vectors")
    }
}
