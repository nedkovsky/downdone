export type DropRecipientKind = 'computer' | 'phone';

export interface DropRecipientInfo {
  id: string;
  name: string;
  kind: DropRecipientKind;
}

export interface DropRecipientSlot {
  info: DropRecipientInfo;
  isGhost: boolean;
}

/**
 * Reconciles AirDrop-style recipient slots with the connected devices.
 *
 * Positions are not bound to a device: outside a drag a disconnected device is
 * removed and the remaining tiles close the gap in their existing order. While a
 * drag is in progress (`freezeDepartures`) a departed device stays in place as a
 * ghost, so the tile under the pointer never moves; a newly connected device takes
 * the first ghost slot, otherwise it is appended at the end.
 */
export function updateDropRecipientSlots(
  slots: readonly DropRecipientSlot[],
  present: readonly DropRecipientInfo[],
  freezeDepartures: boolean,
): DropRecipientSlot[] {
  const remaining = [...present];
  const next: DropRecipientSlot[] = [];

  for (const slot of slots) {
    const index = remaining.findIndex((info) => info.id === slot.info.id);
    if (index >= 0) {
      next.push({ info: remaining.splice(index, 1)[0], isGhost: false });
    } else if (freezeDepartures) {
      next.push({ info: slot.info, isGhost: true });
    }
  }

  for (const info of remaining) {
    const ghost = next.findIndex((slot) => slot.isGhost);
    if (ghost >= 0) next[ghost] = { info, isGhost: false };
    else next.push({ info, isGhost: false });
  }

  return sameSlots(slots, next) ? (slots as DropRecipientSlot[]) : next;
}

function sameSlots(a: readonly DropRecipientSlot[], b: readonly DropRecipientSlot[]): boolean {
  return a.length === b.length && a.every((slot, i) =>
    slot.isGhost === b[i].isGhost &&
    slot.info.id === b[i].info.id &&
    slot.info.name === b[i].info.name &&
    slot.info.kind === b[i].info.kind);
}
