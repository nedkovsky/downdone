// One host per active space generation. One handle per authenticated, negotiated
// connection. Invalidate on access changes; never tie cursor lifetime to storage.
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const maxBytes = 1024;
const interval = 50;
const ttl = 3000;
const monotonic = {
  now: () => performance.now(),
  schedule: (fn, ms) => setTimeout(fn, ms),
  cancel: id => clearTimeout(id),
};
const positive = n => Number.isSafeInteger(n) && n > 0;
const coordinate = n => Number.isFinite(n) && Math.abs(n) <= 1e7;
const text = s => typeof s === 'string' && !!s.trim() && !/[\x00-\x1f\ud800-\udfff]/u.test(s) &&
  encoder.encode(s).length <= 128;
const identifier = s => text(s) && !/[|\x7f]/.test(s);
const roles = new Set(['organizer', 'member', 'viewer']);

export function cursorColor(peerId) {
  let hash = 2166136261;
  for (const byte of encoder.encode(peerId)) hash = Math.imul(hash ^ byte, 16777619);
  return hash & 7;
}

export function smoothCursor(from, to, elapsedMs) {
  const alpha = -Math.expm1(-Math.max(0, elapsedMs) / 60);
  return { x: from.x + alpha * (to.x - from.x), y: from.y + alpha * (to.y - from.y) };
}

export function decodeCursor(bytes, fromHost) {
  if (!(bytes instanceof ArrayBuffer || bytes instanceof Uint8Array) ||
      bytes.byteLength === 0 || bytes.byteLength > maxBytes) return null;
  let frame;
  try { frame = JSON.parse(decoder.decode(bytes)); } catch { return null; }
  if (frame?.type !== 'SPACE_CURSOR' || frame.v !== 1 || !positive(frame.seq)) return null;
  if (fromHost && (!identifier(frame.peer_id) || !text(frame.name) || !positive(frame.epoch) ||
      !Number.isInteger(frame.color) || frame.color < 0 || frame.color > 7)) return null;
  const hidden = frame.hide === true;
  if (!hidden && (!coordinate(frame.x) || !coordinate(frame.y))) return null;
  if (Object.keys(frame).length !== (hidden ? 4 : 5) + (fromHost ? 4 : 0)) return null;
  return frame;
}

function write(send, frame) {
  const bytes = encoder.encode(JSON.stringify(frame));
  if (bytes.length <= maxBytes) {
    try { send(bytes); } catch { /* Lossy by design. No retries on a congested or closed channel. */ }
  }
}

// At most one queued point and one wake-up. A newer point replaces a pending hide too.
function latestOnly(clock, emit) {
  let due = -Infinity, timer, latest, queuedAt;
  function flush() {
    timer = undefined;
    const now = clock.now();
    if (now < due) {
      timer = clock.schedule(flush, Math.ceil(due - now));
      return;
    }
    const frame = latest;
    latest = undefined;
    if (!frame || now - queuedAt >= ttl) return;
    due = now + interval;
    emit(frame);
  }
  return {
    push(frame) {
      latest = frame;
      queuedAt = clock.now();
      if (timer === undefined) flush();
    },
    clear() {
      if (timer !== undefined) clock.cancel(timer);
      timer = latest = undefined;
    },
  };
}

function sender(role, active, push) {
  let seq = 0;
  function enqueue(fields) {
    if (role === 'viewer' || !active() || seq >= Number.MAX_SAFE_INTEGER) return false;
    push({ type: 'SPACE_CURSOR', v: 1, seq: ++seq, ...fields });
    return true;
  }
  return {
    publish: (x, y) => coordinate(x) && coordinate(y) && enqueue({ x, y }),
    hide: () => enqueue({ hide: true }),
  };
}

export function createCursorHost(clock = monotonic) {
  const clients = new Map();
  let closed = false, epoch = 0;
  function attach({ peerId, name, role, current, send }) {
    if (closed || !identifier(peerId) || !text(name) || !roles.has(role) ||
        (clients.size >= 32 && !clients.has(peerId)) || epoch >= Number.MAX_SAFE_INTEGER) {
      throw new Error('Invalid cursor membership');
    }
    clients.get(peerId)?.close();
    const identity = { peer_id: peerId, name, color: cursorColor(peerId), epoch: ++epoch };
    let high = 0, visible = false;
    const active = () => !closed && clients.get(peerId) === client && current();
    function relay(frame) {
      visible = !frame.hide;
      for (const [id, recipient] of clients) {
        if (id !== peerId && recipient.active()) write(recipient.send, { ...frame, ...identity });
      }
    }
    const limiter = latestOnly(clock, frame => { if (active()) relay(frame); });
    function close() {
      if (clients.get(peerId) !== client) return;
      clients.delete(peerId);
      limiter.clear();
      if (!closed && visible) relay({ type: 'SPACE_CURSOR', v: 1, seq: Number.MAX_SAFE_INTEGER, hide: true });
    }
    const client = { active, send, close };
    clients.set(peerId, client);
    return {
      ...sender(role, () => role === 'organizer' && active(), limiter.push),
      receive(bytes) {
        if (role !== 'member' || !active()) return false;
        const frame = decodeCursor(bytes, false);
        if (!frame || frame.seq <= high) return false;
        high = frame.seq;
        limiter.push(frame);
        return true;
      },
      close,
    };
  }
  return {
    attach,
    close() {
      closed = true;
      for (const client of clients.values()) client.close();
    },
  };
}

export function createCursorGuest({ selfId, role, current, send, onCursor }, clock = monotonic) {
  if (!identifier(selfId) || !roles.has(role)) throw new Error('Invalid cursor guest');
  let closed = false;
  const active = () => !closed && current();
  const outgoing = latestOnly(clock, frame => { if (active()) write(send, frame); });
  // Retain high-water marks after expiry so delayed frames cannot resurrect a cursor.
  const peers = new Map();
  function hide(peer) {
    if (peer.timer !== undefined) clock.cancel(peer.timer);
    peer.timer = undefined;
    if (!peer.visible) return;
    peer.visible = false;
    const { peer_id, name, color, epoch, seq } = peer.frame;
    onCursor({ type: 'SPACE_CURSOR', v: 1, peer_id, name, color, epoch, seq, hide: true });
  }
  return {
    ...sender(role, active, outgoing.push),
    receive(bytes) {
      if (!active()) return false;
      const frame = decodeCursor(bytes, true);
      if (!frame || frame.peer_id === selfId) return false;
      let peer = peers.get(frame.peer_id);
      if (peer) {
        const old = peer.frame;
        // A revoke can tie the last representable position exactly once.
        const terminalHide = frame.seq === Number.MAX_SAFE_INTEGER && frame.hide && peer.visible;
        if (frame.epoch < old.epoch || (frame.epoch === old.epoch &&
            ((!terminalHide && frame.seq <= old.seq) || old.name !== frame.name || old.color !== frame.color))) return false;
        if (peer.timer !== undefined) clock.cancel(peer.timer);
      } else {
        // Bound retained tombstones even under rapid guest churn.
        if (peers.size >= 1024) return false;
        peer = { visible: false };
        peers.set(frame.peer_id, peer);
      }
      peer.frame = frame;
      if (frame.hide) hide(peer);
      else {
        peer.visible = true;
        peer.timer = clock.schedule(() => hide(peer), ttl);
        onCursor({ ...frame });
      }
      return true;
    },
    reset() {
      outgoing.clear();
      for (const peer of peers.values()) hide(peer);
    },
    close() {
      if (closed) return;
      closed = true;
      outgoing.clear();
      for (const peer of peers.values()) hide(peer);
      peers.clear();
    },
  };
}

// The guest initiates DCEP only after the host advertises support on the full
// snapshot. Failure of this optional stream never ends the reliable channel.
export function connectCursorGuest({ pc, selfId, role, spaceId, current, onCursor, onMessage, onDetach }) {
  let generation, stream, handle, closed = false;
  function detach() {
    const previous = stream, guest = handle;
    stream = handle = undefined;
    if (previous) {
      previous.onclose = previous.onerror = previous.onmessage = null;
      try { previous.close(); } catch {}
    }
    guest?.close();
    if (previous || guest) {
      try { onDetach?.(); } catch { /* Isolate optional consumers from the catalog. */ }
    }
  }
  function sync(catalog) {
    if (closed) return;
    if (!current() || catalog.catalog_version !== 2 || catalog.cursor_version !== 1 ||
        catalog.space_id !== spaceId || typeof catalog.access_generation !== 'string' ||
        !/^(0|[1-9]\d{0,19})$/.test(catalog.access_generation) ||
        BigInt(catalog.access_generation) > 18446744073709551615n) {
      generation = undefined;
      detach();
      return;
    }
    if (generation === catalog.access_generation) return;
    generation = catalog.access_generation;
    // A pinned SCTP association keeps its existing DCEP stream on reauthorization.
    // Retain monotonic counters and replay barriers, drop all unsent and visible points.
    if (handle) return handle.reset();
    if (closed || !current()) return;
    try {
      const dc = pc.createDataChannel('downdone-space-cursor-v1', { ordered: false, maxRetransmits: 0 });
      stream = dc;
      dc.binaryType = 'arraybuffer';
      const guest = createCursorGuest({
        selfId, role,
        current: () => stream === dc && dc.readyState === 'open' && current(),
        send(bytes) {
          if (dc.bufferedAmount + bytes.length <= 4096 && bytes.length <= (pc.sctp?.maxMessageSize || maxBytes)) dc.send(bytes);
        },
        onCursor(frame) {
          try { onCursor(frame); } catch { /* Isolate optional consumers from the catalog. */ }
        },
      });
      handle = guest;
      dc.onmessage = ({ data }) => {
        if (stream !== dc || closed || !current()) return;
        if (onMessage) {
          try { if (onMessage(data)) return; } catch { /* Isolate optional consumers from the catalog. */ }
        }
        guest.receive(data);
      };
      dc.onclose = dc.onerror = () => { if (stream === dc) detach(); };
    } catch { detach(); }
  }
  function sendUnordered(bytes) {
    if (closed || !stream || stream.readyState !== 'open' || !current() ||
        !(bytes instanceof Uint8Array) || bytes.byteLength === 0 || bytes.byteLength > maxBytes) {
      return false;
    }
    if (stream.bufferedAmount + bytes.byteLength > 4096 ||
        bytes.byteLength > (pc.sctp?.maxMessageSize || maxBytes)) {
      return false;
    }
    try {
      stream.send(bytes);
      return true;
    } catch {
      return false;
    }
  }
  return {
    sync,
    isAttached: () => !closed && Boolean(stream && handle),
    isOpen: () => !closed && Boolean(stream && stream.readyState === 'open' && current()),
    sendUnordered,
    publish: (x, y) => handle?.publish(x, y) ?? false,
    hide: () => handle?.hide() ?? false,
    close() { closed = true; detach(); },
  };
}
