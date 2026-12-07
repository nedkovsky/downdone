import Foundation

/// Recipient shown as an AirDrop-style tile inside the Share drop zone.
struct DropRecipientInfo: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case computer, phone }

    let id: String
    let name: String
    let kind: Kind
}

/// Ordered recipient slots for the Share drop zone.
///
/// Positions are not bound to a specific device: when a device disconnects the
/// remaining tiles close the gap in their existing order. While a drag is in
/// progress (`freezeDepartures`), a disconnected device keeps its slot as a ghost
/// so the tile under the pointer never moves; a newly connected device takes the
/// first ghost slot, otherwise it is appended at the end.
struct DropRecipientSlots: Equatable, Sendable {
    struct Slot: Equatable, Sendable, Identifiable {
        var info: DropRecipientInfo
        var isGhost: Bool
        var id: String { info.id }
    }

    private(set) var slots: [Slot] = []

    var isEmpty: Bool { slots.isEmpty }

    func slot(withID id: String) -> Slot? {
        slots.first { $0.id == id }
    }

    /// Reconciles the slots with the currently connected recipients.
    mutating func update(present: [DropRecipientInfo], freezeDepartures: Bool) {
        var remaining = present
        var next: [Slot] = []
        next.reserveCapacity(max(slots.count, present.count))

        for slot in slots {
            if let index = remaining.firstIndex(where: { $0.id == slot.id }) {
                next.append(Slot(info: remaining.remove(at: index), isGhost: false))
            } else if freezeDepartures {
                next.append(Slot(info: slot.info, isGhost: true))
            }
        }

        for info in remaining {
            if let ghost = next.firstIndex(where: \.isGhost) {
                next[ghost] = Slot(info: info, isGhost: false)
            } else {
                next.append(Slot(info: info, isGhost: false))
            }
        }

        slots = next
    }

    /// Drops ghosts once the drag ends so the remaining tiles close the gaps.
    mutating func releaseGhosts() {
        slots.removeAll(where: \.isGhost)
    }
}
