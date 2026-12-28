// One in-memory arbiter per room session. Bindings, permissions, target metadata,
// versions and monotonic milliseconds must come from the host, never the wire.
const maxTime = (1n << 64n) - 1n;
const lifetime = 2000n;
const coordinate = n => Number.isFinite(n) && Math.abs(n) <= 1e7;
const identifier = s => typeof s === 'string' && s.length > 0;

function validTarget(target) {
  return identifier(target?.id) && (target.kind === 'zone' ? target.parent === '' :
    target.kind === 'card' && (target.parent === '' || identifier(target.parent)));
}

function conflicts(a, b) {
  if (a.kind === b.kind) return a.id === b.id;
  return a.kind === 'zone' ? a.id === b.parent : b.id === a.parent;
}

export function createDragHost(initialToken = 0) {
  if (!Number.isSafeInteger(initialToken) || initialToken < 0) {
    throw new RangeError('Invalid initial drag token');
  }
  const active = new Map();
  let lastToken = initialToken, lastTime = 0n;

  function checkTime(now) {
    if (typeof now !== 'bigint' || now < lastTime || now > maxTime) throw new RangeError('Invalid drag clock');
    lastTime = now;
  }

  function expire(now) {
    checkTime(now);
    const expired = [];
    for (const [binding, grant] of active) {
      if (now < grant.deadline) continue;
      expired.push(grant);
      active.delete(binding);
    }
    return expired;
  }

  return {
    get lastToken() {
      return lastToken;
    },

    get nextDeadline() {
      let next = null;
      for (const { deadline } of active.values()) {
        if (next === null || deadline < next) next = deadline;
      }
      return next;
    },

    begin(binding, writer, target, version, now) {
      const expired = expire(now);
      if (writer !== true || !identifier(binding) ||
          !validTarget(target) || !identifier(version) || now > maxTime - lifetime ||
          lastToken >= Number.MAX_SAFE_INTEGER || active.size >= 32 || active.has(binding)) {
        return { expired, value: null };
      }
      for (const grant of active.values()) {
        if (conflicts(grant.target, target)) return { expired, value: null };
      }
      const { kind, id, parent } = target;
      const value = Object.freeze({
        binding, token: ++lastToken, target: Object.freeze({ kind, id, parent }),
        version, seq: 0, preview: null, deadline: now + lifetime,
      });
      active.set(binding, value);
      return { expired, value };
    },

    preview(binding, token, seq, x, y, now) {
      checkTime(now);
      const grant = active.get(binding);
      if (!grant || grant.token !== token || now >= grant.deadline || now > maxTime - lifetime ||
          !Number.isSafeInteger(seq) || seq <= grant.seq ||
          !coordinate(x) || !coordinate(y)) return null;
      const next = Object.freeze({ ...grant, seq, preview: Object.freeze({ x, y }), deadline: now + lifetime });
      active.set(binding, next);
      return next;
    },

    finish(binding, token, target, version, x, y, now) {
      checkTime(now);
      const grant = active.get(binding);
      if (!grant || grant.token !== token) return { released: null, value: null };
      active.delete(binding);
      const valid = now < grant.deadline && target?.kind === grant.target.kind && target.id === grant.target.id &&
        target.parent === grant.target.parent && version === grant.version && coordinate(x) && coordinate(y);
      // The caller still checks authorization and version atomically at commit.
      return { released: grant, value: valid ? { grant, x, y } : null };
    },

    cancel(binding) {
      const grant = active.get(binding);
      active.delete(binding);
      return grant ? [grant] : [];
    },

    lease: binding => active.get(binding) ?? null,
    activeLeases: () => [...active.values()],
    occupied: target => validTarget(target) && [...active.values()].some(grant => conflicts(grant.target, target)),

    clear() {
      const released = [...active.values()];
      active.clear();
      return released;
    },

    expire,
  };
}

// Guest drag protocol client. Never duplicates host arbitration or touches storage.
const maxPreviewBytes = 1024;
const maxActiveDrags = 32;
const previewIntervalMs = 50;
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const dragEventTag = encoder.encode('SPACE_DRAG_EVENT');
const dragPreviewTag = encoder.encode('SPACE_DRAG_PREVIEW');
const decimalPositiveRe = /^[1-9]\d{0,15}$/;
const decimalUint64Re = /^(0|[1-9]\d{0,19})$/;
const decimalCoordRe = /^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$/;
const dragStatuses = new Set(['granted', 'denied', 'released']);
const guestRoles = new Set(['member', 'viewer']);
const monotonicClock = { now: () => performance.now() };

function normalizeCoordinate(value) {
  if (typeof value !== 'number' || !coordinate(value)) return null;
  return Object.is(value, -0) ? 0 : value;
}

function parseCounter(raw) {
  if (typeof raw !== 'string' || !decimalPositiveRe.test(raw)) return null;
  const value = Number(raw);
  return Number.isSafeInteger(value) && value >= 1 ? value : null;
}

function parseCoordinate(raw) {
  if (typeof raw !== 'string' || !decimalCoordRe.test(raw)) return null;
  return normalizeCoordinate(Number(raw));
}

function isUint64(raw) {
  return typeof raw === 'string' && decimalUint64Re.test(raw) && BigInt(raw) <= 18446744073709551615n;
}

function isPositiveUint64(raw) {
  return isUint64(raw) && raw !== '0';
}

export function childDisplayPosition(confirmedChild, confirmedZone, previewZone) {
  return {
    x: previewZone.x + (confirmedChild.x - confirmedZone.x),
    y: previewZone.y + (confirmedChild.y - confirmedZone.y),
  };
}

function wireIdentifier(raw) {
  return typeof raw === 'string' && raw.trim().length > 0 &&
    !/[|\x00-\x1f\x7f\ud800-\udfff]/u.test(raw) && encoder.encode(raw).byteLength <= 128;
}

function validGeometry(row) {
  return Number.isFinite(row?.board_x) && Number.isFinite(row?.board_y) &&
    Number.isFinite(row?.board_width) && row.board_width > 0 &&
    Number.isFinite(row?.board_height) && row.board_height > 0 &&
    Number.isSafeInteger(row?.board_z_index);
}

function toBytes(input) {
  if (input instanceof ArrayBuffer) return new Uint8Array(input);
  if (input instanceof Uint8Array) return input;
  return null;
}

function containsAscii(haystack, needle) {
  const limit = haystack.byteLength - needle.byteLength;
  outer: for (let i = 0; i <= limit; i++) {
    if (haystack[i] !== needle[0]) continue;
    for (let j = 1; j < needle.byteLength; j++) {
      if (haystack[i + j] !== needle[j]) continue outer;
    }
    return true;
  }
  return false;
}

function parseFrameObject(bytes) {
  if (!bytes || bytes.byteLength === 0 || bytes.byteLength > maxPreviewBytes) return null;
  let frame;
  try { frame = JSON.parse(decoder.decode(bytes)); } catch { return null; }
  return frame !== null && typeof frame === 'object' && !Array.isArray(frame) ? frame : null;
}

function isDragFrameType(input, typeName, tag) {
  const bytes = toBytes(input);
  if (!bytes || bytes.byteLength === 0 || bytes.byteLength > 262144) return false;
  if (bytes.byteLength <= maxPreviewBytes) {
    const frame = parseFrameObject(bytes);
    return frame?.type === typeName;
  }
  // Large catalog pages can contain protocol names inside user text.
  // Only an actual oversized drag frame should bypass the catalog reader.
  if (!containsAscii(bytes, tag)) return false;
  try { return JSON.parse(decoder.decode(bytes))?.type === typeName; }
  catch { return false; }
}

export function isDragEventFrame(bytes) {
  return isDragFrameType(bytes, 'SPACE_DRAG_EVENT', dragEventTag);
}

export function isDragPreviewFrame(bytes) {
  return isDragFrameType(bytes, 'SPACE_DRAG_PREVIEW', dragPreviewTag);
}

export function decodeDragSubscribe(input) {
  const frame = parseFrameObject(toBytes(input));
  if (!frame || frame.type !== 'SPACE_DRAG_SUBSCRIBE') return null;
  const keys = Object.keys(frame);
  if (keys.length === 1) {
    return { type: 'SPACE_DRAG_SUBSCRIBE', zone_drag_version: null };
  }
  if (keys.length === 2 && frame.zone_drag_version === 1) {
    return { type: 'SPACE_DRAG_SUBSCRIBE', zone_drag_version: 1 };
  }
  return null;
}

export function decodeDragBegin(input, allowExtended = false) {
  const frame = parseFrameObject(toBytes(input));
  if (!frame || frame.type !== 'SPACE_DRAG_BEGIN' || typeof frame.revision !== 'string') return null;
  const keys = Object.keys(frame);
  if ('item_id' in frame) {
    if (keys.length !== 3 || !wireIdentifier(frame.item_id) || !isUint64(frame.revision)) return null;
    return {
      type: 'SPACE_DRAG_BEGIN',
      item_id: frame.item_id,
      revision: frame.revision,
    };
  }
  if (!allowExtended || !wireIdentifier(frame.target_id)) return null;
  if (frame.target_kind === 'zone') {
    if (keys.length !== 4 || !isPositiveUint64(frame.revision)) return null;
    return {
      type: 'SPACE_DRAG_BEGIN',
      target_kind: 'zone',
      target_id: frame.target_id,
      revision: frame.revision,
    };
  }
  if (frame.target_kind === 'card') {
    if (keys.length !== 6 || !wireIdentifier(frame.zone_id) ||
        !isUint64(frame.revision) || !isPositiveUint64(frame.zone_revision)) return null;
    return {
      type: 'SPACE_DRAG_BEGIN',
      target_kind: 'card',
      target_id: frame.target_id,
      revision: frame.revision,
      zone_id: frame.zone_id,
      zone_revision: frame.zone_revision,
    };
  }
  return null;
}

export function decodeDragCancel(input) {
  const frame = parseFrameObject(toBytes(input));
  if (!frame || frame.type !== 'SPACE_DRAG_CANCEL' || Object.keys(frame).length !== 2) return null;
  if (parseCounter(frame.token) === null) return null;
  return { type: 'SPACE_DRAG_CANCEL', token: frame.token };
}

export function decodeDragEvent(input, allowExtended = false) {
  const frame = parseFrameObject(toBytes(input));
  if (!frame || frame.type !== 'SPACE_DRAG_EVENT') return null;
  if (typeof frame.status !== 'string' || !dragStatuses.has(frame.status)) return null;
  if (!wireIdentifier(frame.peer_id) || typeof frame.token !== 'string') return null;
  if (frame.status === 'denied') {
    if (frame.token !== '0') return null;
  } else if (parseCounter(frame.token) === null) {
    return null;
  }
  const keys = Object.keys(frame);
  if ('item_id' in frame) {
    if (keys.length !== 5 || !wireIdentifier(frame.item_id)) return null;
    return {
      type: 'SPACE_DRAG_EVENT',
      status: frame.status,
      item_id: frame.item_id,
      peer_id: frame.peer_id,
      token: frame.token,
    };
  }
  if (!allowExtended || !wireIdentifier(frame.target_id)) return null;
  if (frame.target_kind === 'zone') {
    if (keys.length !== 6) return null;
    return {
      type: 'SPACE_DRAG_EVENT',
      status: frame.status,
      target_kind: 'zone',
      target_id: frame.target_id,
      peer_id: frame.peer_id,
      token: frame.token,
    };
  }
  if (frame.target_kind === 'card') {
    if (keys.length !== 7 || !wireIdentifier(frame.zone_id)) return null;
    return {
      type: 'SPACE_DRAG_EVENT',
      status: frame.status,
      target_kind: 'card',
      target_id: frame.target_id,
      zone_id: frame.zone_id,
      peer_id: frame.peer_id,
      token: frame.token,
    };
  }
  return null;
}

export function decodeDragPreview(input) {
  const frame = parseFrameObject(toBytes(input));
  if (!frame || frame.type !== 'SPACE_DRAG_PREVIEW' || Object.keys(frame).length !== 5) return null;
  if (parseCounter(frame.token) === null) return null;
  const seq = parseCounter(frame.seq);
  const x = parseCoordinate(frame.x);
  const y = parseCoordinate(frame.y);
  if (seq === null || x === null || y === null) return null;
  return { type: 'SPACE_DRAG_PREVIEW', token: frame.token, seq, x, y };
}

export function createDragGuest({
  selfId,
  role,
  spaceId,
  current,
  sendControl,
  sendPreview,
  isPreviewOpen,
  isUnorderedAttached,
  onDrag,
  zoneDrag = false,
}, clock = monotonicClock) {
  if (!wireIdentifier(selfId) || !wireIdentifier(spaceId) ||
      typeof current !== 'function' || typeof sendControl !== 'function' || typeof sendPreview !== 'function' ||
      (typeof role !== 'function' && !guestRoles.has(role))) {
    throw new Error('Invalid drag guest');
  }
  const extendedEnabled = zoneDrag === true;
  let closed = false, subscribed = false, zoneDragSubscribed = false, generation, catalogRef;
  const active = new Map();
  // Grants arrive on the ordered catalog stream. The host never reuses a
  // token during the session, even when the access generation changes.
  let highestGrant = 0;

  function resolveRole() {
    const value = typeof role === 'function' ? role() : role;
    return typeof value === 'string' && guestRoles.has(value) ? value : null;
  }

  function eventTarget(frame) {
    if ('item_id' in frame) return Object.freeze({ kind: 'card', id: frame.item_id, parent: '' });
    if (frame.target_kind === 'zone') return Object.freeze({ kind: 'zone', id: frame.target_id, parent: '' });
    return Object.freeze({ kind: 'card', id: frame.target_id, parent: frame.zone_id });
  }

  function formatEvent(status, target, peerId, token, point) {
    if (!extendedEnabled) {
      return { status, item_id: target.id, peer_id: peerId, token, point };
    }
    const event = {
      status,
      item_id: target.id,
      target_kind: target.kind,
      target_id: target.id,
      peer_id: peerId,
      token,
      point,
    };
    if (target.kind === 'card' && target.parent !== '') event.zone_id = target.parent;
    return event;
  }

  function emit(event) {
    try { onDrag?.(event); } catch { /* Isolate optional consumers from the catalog. */ }
  }

  function releaseEntry(token, drag) {
    active.delete(token);
    emit(formatEvent('released', drag.target, drag.peerId, token, null));
  }

  function releaseSelfIfNotMember() {
    if (resolveRole() === 'member') return;
    for (const [token, drag] of [...active.entries()]) {
      if (drag.peerId === selfId) releaseEntry(token, drag);
    }
  }

  function clearActive() {
    const snapshot = [...active.entries()];
    active.clear();
    for (const [token, drag] of snapshot) {
      emit(formatEvent('released', drag.target, drag.peerId, token, null));
    }
  }

  function reset() {
    clearActive();
    subscribed = false;
    zoneDragSubscribed = false;
    generation = undefined;
    catalogRef = undefined;
  }

  function sendJsonControl(payload) {
    const bytes = encoder.encode(JSON.stringify(payload));
    try {
      return sendControl(bytes) !== false;
    } catch {
      return false;
    }
  }

  function findConfirmedLooseItem(item) {
    if (!catalogRef || !Array.isArray(catalogRef.items) || !item || typeof item !== 'object') return null;
    if (item.deleted || item.zone_id != null || !wireIdentifier(item.item_id)) return null;
    if (item.space_id !== undefined && item.space_id !== spaceId) return null;
    const cur = catalogRef.items.find(row => row?.item_id === item.item_id);
    if (!cur || cur.deleted || cur.zone_id != null) return null;
    if (!isUint64(cur.item_revision) || cur.item_revision !== item.item_revision) return null;
    if (cur.access_generation !== generation || item.access_generation !== generation) return null;
    if (!validGeometry(cur)) return null;
    return cur;
  }

  function findConfirmedZone(zone) {
    if (!catalogRef || !Array.isArray(catalogRef.zones) || !zone || typeof zone !== 'object') return null;
    if (!wireIdentifier(zone.zone_id)) return null;
    if (zone.space_id !== undefined && zone.space_id !== spaceId) return null;
    let cur;
    for (const entry of catalogRef.zones) {
      if (entry?.zone_id === zone.zone_id) {
        if (cur) return null;
        cur = entry;
      }
    }
    if (!cur || !isPositiveUint64(cur.revision) || cur.revision !== zone.revision) return null;
    if (!validGeometry(cur)) return null;
    return cur;
  }

  function findConfirmedNestedItem(item) {
    if (!catalogRef || !Array.isArray(catalogRef.items) || !Array.isArray(catalogRef.zones) ||
        !item || typeof item !== 'object') return null;
    if (item.deleted || item.zone_id == null || !wireIdentifier(item.item_id) || !wireIdentifier(item.zone_id)) return null;
    if (item.space_id !== undefined && item.space_id !== spaceId) return null;
    let cur;
    for (const entry of catalogRef.items) {
      if (entry?.item_id === item.item_id) {
        if (cur) return null;
        cur = entry;
      }
    }
    if (!cur || cur.deleted || cur.zone_id !== item.zone_id) return null;
    if (!isUint64(cur.item_revision) || cur.item_revision !== item.item_revision) return null;
    if (cur.access_generation !== generation || item.access_generation !== generation) return null;
    if (!validGeometry(cur)) return null;
    let zone;
    for (const entry of catalogRef.zones) {
      if (entry?.zone_id === cur.zone_id) {
        if (zone) return null;
        zone = entry;
      }
    }
    if (!zone || !isPositiveUint64(zone.revision) || !validGeometry(zone)) return null;
    return { item: cur, zone };
  }

  function findActiveForTarget(kind, id, parent) {
    for (const drag of active.values()) {
      if (drag.target.kind === kind && drag.target.id === id && drag.target.parent === parent) return drag;
    }
    return null;
  }

  function hasConflict(target) {
    for (const drag of active.values()) {
      if (conflicts(drag.target, target)) return true;
    }
    return false;
  }

  return {
    sync(catalog) {
      if (closed || !current() || !catalog ||
          catalog.catalog_version !== 2 || catalog.cursor_version !== 1 || catalog.drag_version !== 1 ||
          catalog.space_id !== spaceId || !isUint64(catalog.access_generation) ||
          (isUnorderedAttached && !isUnorderedAttached()) || resolveRole() === null) {
        reset();
        return false;
      }
      const wantZoneDrag = extendedEnabled &&
        catalog.zone_commands_version === 1 && catalog.zone_drag_version === 1;
      if ((generation !== undefined && generation !== catalog.access_generation) ||
          (subscribed && zoneDragSubscribed !== wantZoneDrag)) {
        clearActive();
        subscribed = false;
        zoneDragSubscribed = false;
      }
      generation = catalog.access_generation;
      catalogRef = catalog;
      // A snapshot may remove a target before the reliable release arrives.
      // Keep independent namespaces for zones and cards sharing the same ID.
      for (const [token, drag] of [...active]) {
        const { kind, id, parent } = drag.target;
        const present = kind === 'zone'
          ? catalog.zones?.some(zone => zone.zone_id === id)
          : catalog.items?.some(item => !item.deleted && item.item_id === id && (item.zone_id ?? '') === parent);
        if (!present) releaseEntry(token, drag);
      }
      releaseSelfIfNotMember();
      if (!subscribed) {
        const subPayload = wantZoneDrag
          ? { type: 'SPACE_DRAG_SUBSCRIBE', zone_drag_version: 1 }
          : { type: 'SPACE_DRAG_SUBSCRIBE' };
        if (!sendJsonControl(subPayload)) {
          reset();
          return false;
        }
        subscribed = true;
        zoneDragSubscribed = wantZoneDrag;
      }
      return true;
    },

    subscribed: () => !closed && subscribed && current(),
    zoneDragSubscribed: () => !closed && subscribed && zoneDragSubscribed && current(),
    generation: () => (!closed && subscribed && current() ? generation : undefined),

    activeDrags() {
      return [...active.values()].map(d => {
        const row = {
          token: d.token,
          item_id: d.target.id,
          peer_id: d.peerId,
          preview: d.preview ? { x: d.preview.x, y: d.preview.y } : null,
        };
        if (extendedEnabled) {
          row.target_kind = d.target.kind;
          row.target_id = d.target.id;
          if (d.target.kind === 'card' && d.target.parent !== '') row.zone_id = d.target.parent;
        }
        return row;
      });
    },

    displayPosition(itemOrId) {
      if (typeof itemOrId === 'object' && itemOrId !== null &&
          itemOrId.space_id !== undefined && itemOrId.space_id !== spaceId) return null;
      const itemId = typeof itemOrId === 'string' ? itemOrId : itemOrId?.item_id;
      if (!wireIdentifier(itemId)) return null;
      const confirmed = Array.isArray(catalogRef?.items)
        ? catalogRef.items.find(row => row?.item_id === itemId && !row.deleted)
        : undefined;
      const fallback = !catalogRef && typeof itemOrId === 'object' && itemOrId !== null && !itemOrId.deleted
        ? itemOrId
        : undefined;
      const item = confirmed ?? fallback;
      if (!item) return null;
      const parent = item.zone_id ?? '';
      const drag = findActiveForTarget('card', itemId, parent);
      if (drag?.preview) {
        return { x: drag.preview.x, y: drag.preview.y, dragging: true, token: drag.token, peer_id: drag.peerId };
      }
      if (parent !== '' && item && Number.isFinite(item.board_x) && Number.isFinite(item.board_y) &&
          Array.isArray(catalogRef?.zones)) {
        const zoneDrag = findActiveForTarget('zone', parent, '');
        if (zoneDrag?.preview) {
          const confirmedZone = catalogRef.zones.find(z => z?.zone_id === parent);
          if (confirmedZone && Number.isFinite(confirmedZone.board_x) && Number.isFinite(confirmedZone.board_y)) {
            const derived = childDisplayPosition(
              { x: item.board_x, y: item.board_y },
              { x: confirmedZone.board_x, y: confirmedZone.board_y },
              zoneDrag.preview,
            );
            return { x: derived.x, y: derived.y, dragging: true, token: zoneDrag.token, peer_id: zoneDrag.peerId };
          }
        }
      }
      if (item && Number.isFinite(item.board_x) && Number.isFinite(item.board_y)) {
        return {
          x: item.board_x,
          y: item.board_y,
          dragging: Boolean(drag),
          token: drag?.token ?? null,
          peer_id: drag?.peerId ?? null,
        };
      }
      return null;
    },

    displayZonePosition(zoneOrId) {
      if (typeof zoneOrId === 'object' && zoneOrId !== null &&
          zoneOrId.space_id !== undefined && zoneOrId.space_id !== spaceId) return null;
      const zoneId = typeof zoneOrId === 'string' ? zoneOrId : zoneOrId?.zone_id;
      if (!wireIdentifier(zoneId)) return null;
      const confirmed = Array.isArray(catalogRef?.zones)
        ? catalogRef.zones.find(z => z?.zone_id === zoneId)
        : undefined;
      const fallback = !catalogRef && typeof zoneOrId === 'object' && zoneOrId !== null
        ? zoneOrId
        : undefined;
      const zone = confirmed ?? fallback;
      if (!zone) return null;
      const drag = findActiveForTarget('zone', zoneId, '');
      if (drag?.preview) {
        return { x: drag.preview.x, y: drag.preview.y, dragging: true, token: drag.token, peer_id: drag.peerId };
      }
      if (zone && Number.isFinite(zone.board_x) && Number.isFinite(zone.board_y)) {
        return {
          x: zone.board_x,
          y: zone.board_y,
          dragging: Boolean(drag),
          token: drag?.token ?? null,
          peer_id: drag?.peerId ?? null,
        };
      }
      return null;
    },

    begin(item) {
      releaseSelfIfNotMember();
      if (closed || !current() || !subscribed || resolveRole() !== 'member') return false;
      if (item?.zone_id != null) {
        if (!zoneDragSubscribed) return false;
        const resolved = findConfirmedNestedItem(item);
        if (!resolved) return false;
        return sendJsonControl({
          type: 'SPACE_DRAG_BEGIN',
          target_kind: 'card',
          target_id: resolved.item.item_id,
          revision: resolved.item.item_revision,
          zone_id: resolved.zone.zone_id,
          zone_revision: resolved.zone.revision,
        });
      }
      const cur = findConfirmedLooseItem(item);
      if (!cur) return false;
      return sendJsonControl({ type: 'SPACE_DRAG_BEGIN', item_id: cur.item_id, revision: cur.item_revision });
    },

    beginZone(zone) {
      releaseSelfIfNotMember();
      if (closed || !current() || !subscribed || !zoneDragSubscribed || resolveRole() !== 'member') return false;
      const cur = findConfirmedZone(zone);
      if (!cur) return false;
      return sendJsonControl({
        type: 'SPACE_DRAG_BEGIN',
        target_kind: 'zone',
        target_id: cur.zone_id,
        revision: cur.revision,
      });
    },

    preview(token, x, y) {
      releaseSelfIfNotMember();
      if (closed || !current() || !subscribed || resolveRole() !== 'member') return false;
      if (isPreviewOpen && !isPreviewOpen()) return false;
      if (parseCounter(token) === null) return false;
      const drag = active.get(token);
      if (!drag || drag.peerId !== selfId) return false;
      const nx = normalizeCoordinate(x);
      const ny = normalizeCoordinate(y);
      if (nx === null || ny === null) return false;
      const now = clock.now();
      if (!Number.isFinite(now) || now < drag.nextSendAt || drag.sentSeq >= Number.MAX_SAFE_INTEGER) return false;
      const nextSeq = drag.sentSeq + 1;
      const bytes = encoder.encode(JSON.stringify({
        type: 'SPACE_DRAG_PREVIEW',
        token,
        seq: String(nextSeq),
        x: String(nx),
        y: String(ny),
      }));
      if (bytes.byteLength > maxPreviewBytes) return false;
      let sent = false;
      try { sent = sendPreview(bytes) === true; } catch { sent = false; }
      if (!sent) return false;
      drag.sentSeq = nextSeq;
      drag.nextSendAt = now + previewIntervalMs;
      drag.preview = Object.freeze({ x: nx, y: ny });
      return true;
    },

    cancel(token) {
      releaseSelfIfNotMember();
      if (closed || !current() || !subscribed || resolveRole() !== 'member') return false;
      if (parseCounter(token) === null) return false;
      const drag = active.get(token);
      if (!drag || drag.peerId !== selfId) return false;
      return sendJsonControl({ type: 'SPACE_DRAG_CANCEL', token });
    },

    canFinish(item, x, y, token) {
      releaseSelfIfNotMember();
      if (closed || !current() || !subscribed || resolveRole() !== 'member') return false;
      // Released/expired tokens are still sent for host arbitration of late finishes.
      if (parseCounter(token) === null) return false;
      if (normalizeCoordinate(x) === null || normalizeCoordinate(y) === null) return false;
      if (item?.zone_id != null) {
        return zoneDragSubscribed && Boolean(findConfirmedNestedItem(item));
      }
      return Boolean(findConfirmedLooseItem(item));
    },

    canFinishZone(zone, x, y, token) {
      releaseSelfIfNotMember();
      if (closed || !current() || !subscribed || !zoneDragSubscribed || resolveRole() !== 'member') return false;
      if (parseCounter(token) === null) return false;
      if (normalizeCoordinate(x) === null || normalizeCoordinate(y) === null) return false;
      return Boolean(findConfirmedZone(zone));
    },

    receiveEvent(input) {
      if (closed || !current() || !subscribed) return false;
      const frame = decodeDragEvent(input, zoneDragSubscribed);
      if (!frame) return false;
      const target = eventTarget(frame);
      if (frame.status === 'granted') {
        if (Number(frame.token) <= highestGrant || active.size >= maxActiveDrags) return false;
        if (hasConflict(target)) return false;
        highestGrant = Number(frame.token);
        active.set(frame.token, {
          token: frame.token,
          target,
          peerId: frame.peer_id,
          receivedSeq: 0,
          sentSeq: 0,
          nextSendAt: -Infinity,
          preview: null,
        });
      } else if (frame.status === 'released') {
        const drag = active.get(frame.token);
        if (!drag || drag.target.kind !== target.kind || drag.target.id !== target.id ||
            drag.target.parent !== target.parent || drag.peerId !== frame.peer_id) return false;
        active.delete(frame.token);
      } else if (frame.status === 'denied') {
        if (frame.token !== '0' || frame.peer_id !== selfId) return false;
      }
      emit(formatEvent(frame.status, target, frame.peer_id, frame.token, null));
      return true;
    },

    receivePreview(input) {
      if (closed || !current() || !subscribed) return false;
      const frame = decodeDragPreview(input);
      if (!frame) return false;
      const drag = active.get(frame.token);
      if (!drag || drag.peerId === selfId || frame.seq <= drag.receivedSeq) return false;
      drag.receivedSeq = frame.seq;
      drag.preview = Object.freeze({ x: frame.x, y: frame.y });
      emit(formatEvent('preview', drag.target, drag.peerId, frame.token, { x: frame.x, y: frame.y }));
      return true;
    },

    reset,
    close() {
      if (closed) return;
      closed = true;
      reset();
    },
  };
}
