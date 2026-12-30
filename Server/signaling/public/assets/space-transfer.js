import { StreamingSHA256 } from './sha256-stream.js';
import { createDirectLink, verifyGrant } from './space-direct.js';

// Only adapters with a trusted local owner and an independent replay guard may accept inbound grants.
export function createTransferGuest(options) {
  const { spaceId, selfId, organizerId, organizerPublicKeyB64, status, owner } = options;
  const slots = new Map(), retired = new Map();
  let generation, closed = false, chain = Promise.resolve(), queued = 0;
  const downloads = createFileDownloads({ status, request: requestTransfer, cancel: id => retire(slots.get(id)),
    existing: id => slots.get(id)?.ready && slots.get(id).link.pull, metadata: options.metadata, onChange: options.onDownload });
  function send(frame) {
    try { return !closed && options.send(frame) !== false; } catch { return false; }
  }
  function control(name, fields = {}) {
    return send({ type: 'SPACE_TRANSFER_' + name, transfer_control_version: 1, ...fields });
  }
  function valid(slot) {
    if (closed || !generation || slots.get(slot.id) !== slot) return false;
    const live = status(slot.item), now = Date.now();
    return live?.isOriginalVerified && live.contentVersion === slot.version &&
      owner(slot.item) === (slot.inbound ? selfId : slot.peer) &&
      (!slot.grant || (now >= Number(slot.grant.issued_at_ms) && now < Number(slot.grant.expires_at_ms)));
  }
  function detach(slot) {
    clearTimeout(slot.renewal);
    clearTimeout(slot.disconnect);
    const old = slot.link;
    slot.ready = false;
    slot.link = undefined;
    old?.close();
  }
  function retire(slot, notify = true, reason) {
    if (!slot || slots.get(slot.id) !== slot) return false;
    slots.delete(slot.id);
    options.onActivity?.(slots.size > 0);
    if (slot.inbound && slot.grant) retired.set(slot.id, Number(slot.grant.expires_at_ms));
    clearTimeout(slot.timer);
    detach(slot);
    downloads.disconnect(slot.id, reason);
    if (notify) control('CANCEL', { transfer_id: slot.id });
    return true;
  }
  function reconcile() {
    for (const slot of slots.values()) if (!valid(slot)) retire(slot);
  }
  function configure(catalog) {
    const next = catalog?.space_id === spaceId && catalog.catalog_version === 2 &&
      catalog.file_status_version === 1 && catalog.transfer_control_version === 1 &&
      catalog.direct_link_version === 1 && organizerPublicKeyB64 && catalog.access_generation;
    if (generation !== next) {
      for (const slot of slots.values()) retire(slot);
      generation = undefined;
      if (next && control('SUBSCRIBE') && control('DIRECT_SUBSCRIBE')) generation = next;
    }
    reconcile();
  }
  function requestTransfer(item) {
    reconcile();
    const live = status(item), peer = owner(item);
    if (closed || !generation || !live?.isOriginalVerified || !peer || peer === selfId) return null;
    for (const slot of slots.values()) if (slot.item === item) return slot.id;
    if (slots.size >= 32) return null;
    const id = 'xfer-' + crypto.randomUUID();
    const slot = { id, item, peer, version: live.contentVersion };
    slots.set(id, slot);
    options.onActivity?.(true);
    slot.timer = setTimeout(() => retire(slot), 15000);
    if (!control('REQUEST', { transfer_id: id, item_id: item, content_version: slot.version })) {
      retire(slot, false);
      return null;
    }
    return id;
  }
  function scheduleRenewal(slot, grant) {
    const expires = Number(grant.expires_at_ms);
    const lifetime = expires - Number(grant.issued_at_ms);
    const advance = Math.min(20000, Math.max(Math.floor(lifetime / 5), Math.min(2000, Math.floor(lifetime / 2))));
    slot.renewal = setTimeout(() => {
      if (slot.grant !== grant || !slot.ready) return;
      if (!valid(slot)) return retire(slot);
      control('RENEW', { transfer_id: slot.id, grant_id: grant.grant_id });
    }, Math.max(0, expires - advance - Date.now()));
  }
  function connect(slot, peerDeviceId) {
    const grant = slot.grant;
    const current = () => slots.get(slot.id) === slot && slot.link === link && slot.grant === grant;
    const link = createDirectLink({
      grant, selfId, peerPublicKeyB64: slot.key, iceServers: options.iceServers,
      sign: async bytes => {
        if (!current() || !valid(slot)) throw new Error('Inactive transfer');
        const signature = await options.sign(bytes, grant);
        if (!current() || !valid(slot)) throw new Error('Inactive transfer');
        return signature;
      },
      createPeer: options.createPeer,
      send: data => current() && valid(slot) && send(data),
      async readChunk(offset) {
        if (!current() || !valid(slot) || !slot.ready || !slot.inbound) throw new Error('Inactive transfer');
        const chunk = await options.readChunk(grant, peerDeviceId, offset);
        if (!current() || !valid(slot)) throw new Error('Inactive transfer');
        return chunk;
      },
      async onBlock(parts) {
        if (!current() || !valid(slot) || !slot.ready) throw new Error('Inactive transfer');
        await downloads.receive(slot.id, parts);
      },
      async onReady() {
        if (!current()) return;
        if (!valid(slot)) return retire(slot);
        if (slot.inbound) {
          try { await options.redeem(grant, peerDeviceId); }
          catch { if (current()) retire(slot); return; }
          if (!current()) return;
          if (!valid(slot)) return retire(slot);
        }
        slot.ready = true;
        if (!slot.inbound) {
          scheduleRenewal(slot, grant);
          downloads.ready(slot.id, link.pull);
        }
      },
      onFail() {
        if (!current()) return;
        // The remote side can close its previous link just before the new GRANT arrives.
        if (slot.ready && Number(grant.expires_at_ms) - Date.now() <= 21000 && valid(slot)) {
          detach(slot);
          slot.disconnect = setTimeout(() => { if (slot.grant === grant) retire(slot); }, 1000);
        } else retire(slot);
      },
    });
    slot.link = link;
    link.start();
  }
  async function process(frame, slot) {
    if (!valid(slot)) return retire(slot);
    if (frame.type === 'SPACE_TRANSFER_SIGNAL') {
      if (slot.link && frame.grant_id === slot.grant.grant_id) slot.link.receive(frame);
      return;
    }
    if (frame.transfer_control_version !== 1) return;
    if (frame.type === 'SPACE_TRANSFER_ENDED') return retire(slot, false, frame.reason);
    if (frame.type === 'SPACE_TRANSFER_GRANT') {
      const g = frame.grant, key = frame.peer_public_key_b64;
      if (typeof key !== 'string' || !key || (slot.peer === organizerId) !== (key === organizerPublicKeyB64) ||
          g.space_id !== spaceId || g.access_generation !== generation ||
          g.requester_device_id !== (slot.inbound ? slot.peer : selfId) ||
          g.organizer_device_id !== organizerId || g.owner_device_id !== (slot.inbound ? selfId : slot.peer) ||
          g.item_id !== slot.item || g.content_version !== slot.version || g.transfer_id !== slot.id ||
          (slot.key && slot.key !== key)) return retire(slot);
      if (slot.grant && (slot.grant.grant_id === g.grant_id ||
          Number(g.expires_at_ms) <= Number(slot.grant.expires_at_ms) ||
          Number(g.issued_at_ms) >= Number(slot.grant.expires_at_ms) ||
          Number(g.issued_at_ms) < Number(slot.grant.issued_at_ms))) return;
      if (Date.now() < Number(g.issued_at_ms) || Date.now() >= Number(g.expires_at_ms)) return retire(slot);
      await verifyGrant(g, organizerPublicKeyB64);
      if (!valid(slot) || Date.now() >= Number(g.expires_at_ms)) return retire(slot);
      detach(slot);
      slot.disconnect = undefined;
      slot.grant = Object.freeze({ ...g });
      slot.key = key;
      clearTimeout(slot.timer);
      slot.timer = setTimeout(() => retire(slot), Number(g.expires_at_ms) - Date.now());
    } else if (frame.type === 'SPACE_TRANSFER_CONNECT' && !slot.link && !slot.disconnect && slot.grant &&
               frame.grant_id === slot.grant.grant_id && frame.peer_device_id === slot.peer) {
      connect(slot, frame.peer_device_id);
    }
  }
  function receive(frame) {
    if (typeof frame?.type !== 'string' || !frame.type.startsWith('SPACE_TRANSFER_')) return false;
    if (closed || !generation) return true;
    const g = frame.type === 'SPACE_TRANSFER_GRANT' ? frame.grant : undefined;
    const id = g ? g.transfer_id : frame.transfer_id;
    let slot = slots.get(id);
    if (!slot && options.redeem && g?.owner_device_id === selfId &&
        frame.transfer_control_version === 1 && typeof id === 'string' && id.length <= 128) {
      const now = Date.now();
      for (const [key, expiry] of retired) if (expiry <= now) retired.delete(key);
      if (retired.has(id) || slots.size >= 32 || retired.size + slots.size >= 512) {
        control('CANCEL', { transfer_id: id });
        return true;
      }
      // Reserve before the asynchronous verification so a following CONNECT stays in order.
      slot = { id, item: g.item_id, peer: g.requester_device_id, inbound: true, version: g.content_version };
      slots.set(id, slot);
      options.onActivity?.(true);
      slot.timer = setTimeout(() => retire(slot), 15000);
    }
    if (!slot) return true;
    if (queued >= 128) { retire(slot); return true; }
    queued++;
    chain = chain.then(() => process(frame, slot)).catch(() => retire(slot)).finally(() => { queued--; });
    return true;
  }
  return {
    ...downloads.api, configure, reconcile, receive, requestTransfer, cancelTransfer: id => retire(slots.get(id)),
    activeTransferGrants() { reconcile(); return [...slots.values()].flatMap(s => s.grant ? [s.grant] : []); },
    readyTransferIds() { reconcile(); return [...slots.values()].filter(s => s.ready).map(s => s.id); },
    close() { closed = true; downloads.close(); for (const slot of slots.values()) retire(slot, false); retired.clear(); },
  };
}

// A task owns the checkpoint. The short-lived grant and PeerConnection may change
// while its destination, digest and public ID remain the same.
export function createFileDownloads({ status, request, cancel, metadata, onChange, existing }) {
  const tasks = new Map();
  let closed = false;
  const running = t => ['connecting', 'receiving', 'paused'].includes(t?.state);
  const snapshot = ({ id, itemId, bytes, total, state, speed, sha256, error }) =>
    Object.freeze({ id, itemId, bytes, total, state, speed, sha256, error });
  function publish(t) {
    try { onChange?.(snapshot(t)); } catch {}
  }
  function stop(t, state, error) {
    if (!running(t)) return false;
    const key = t.key;
    t.key = t.pull = t.waiting = null;
    t.state = state;
    t.error = error;
    t.speed = 0;
    clearTimeout(t.timer);
    if (state === 'failed' || state === 'cancelled') {
      t.parts = null;
      Promise.resolve().then(() => t.sink?.abort()).catch(() => {});
    }
    if (key) cancel(key);
    publish(t);
    return true;
  }
  function pull(t) {
    if (t.state !== 'receiving' || !t.pull || t.waiting || t.writing) return;
    if (!valid(t)) return stop(t, 'failed', 'unavailable');
    t.waiting = t.pull;
    t.timer = setTimeout(() => stop(t, 'paused', 'timeout'), 30000);
    try { t.pull(t.bytes); } catch { stop(t, 'paused', 'disconnected'); }
  }
  function valid(t) {
    const live = status(t.itemId);
    return !closed && live?.isOriginalVerified && live.contentVersion === t.version;
  }
  function find(key) {
    return key && [...tasks.values()].find(t => t.key === key);
  }
  function ready(key, send) {
    const t = find(key);
    if (!t || t.pull === send) return;
    clearTimeout(t.timer);
    t.waiting = null;
    t.pull = send;
    if (t.state !== 'paused') {
      t.state = 'receiving';
      publish(t);
      pull(t);
    }
  }
  async function start(t) {
    if (t.requesting) return;
    if (!valid(t)) return stop(t, 'failed', 'unavailable');
    t.requesting = true;
    t.state = 'connecting';
    t.started = performance.now();
    t.base = t.bytes;
    t.error = undefined;
    publish(t);
    let key;
    try { if (running(t)) key = await request(t.itemId); } catch {}
    t.requesting = false;
    if (!running(t) || !valid(t)) {
      if (key) cancel(key);
      return stop(t, 'failed', 'unavailable');
    }
    if (!key) return stop(t, 'failed', 'denied');
    t.key = key;
    const send = existing?.(key);
    if (send) ready(key, send);
    if (t.state === 'connecting') {
      t.timer = setTimeout(() => stop(t, 'paused', 'timeout'), 30000);
    }
  }
  async function downloadFile(itemId, info = metadata?.(itemId), sink) {
    for (const t of tasks.values()) {
      if (t.itemId !== itemId || !running(t)) continue;
      const current = status(itemId);
      if (current && current.contentVersion !== t.version) stop(t, 'failed', 'version_changed');
      else return t.id;
    }
    const total = info?.size;
    const live = status(itemId);
    if (closed || !live?.isOriginalVerified || !Number.isSafeInteger(total) || total < 0 ||
        (info.sha256 != null && !/^[a-f0-9]{64}$/.test(info.sha256))) return null;
    // The browser Blob fallback has a session-wide bound. Streaming destinations
    // can accept larger originals without retaining chunks on the JS heap.
    const memory = [...tasks.values()].reduce((n, t) => n + (t.parts || t.result ? t.total : 0), 0);
    if (!sink && total + memory > 128 * 1024 * 1024) return null;
    if (tasks.size >= 128) return null;
    const id = 'download-' + crypto.randomUUID();
    const t = { id, itemId, total, version: live.contentVersion, bytes: 0, speed: 0,
      expected: info.sha256, sink, parts: sink ? null : [], hash: new StreamingSHA256() };
    tasks.set(id, t);
    void start(t);
    return id;
  }
  async function receive(key, parts) {
    const t = find(key);
    if (!t || !t.waiting || t.writing || !valid(t)) throw new Error('Unexpected download block');
    clearTimeout(t.timer);
    t.waiting = null;
    const [kind, offset, value] = parts;
    t.writing = true;
    try {
      if (offset !== String(t.bytes)) throw new Error();
      if (kind === 'data') {
        const raw = atob(value);
        if (!raw.length || raw.length !== Math.min(12288, t.total - t.bytes) || btoa(raw) !== value) throw new Error();
        const data = Uint8Array.from(raw, c => c.charCodeAt(0));
        if (t.sink) await t.sink.write(data);
        else t.parts.push(data);
        if (!running(t)) return;
        t.hash.update(data);
        t.bytes += data.length;
        t.speed = t.state === 'paused' ? 0 : Math.round((t.bytes - t.base) * 1000 / Math.max(1, performance.now() - t.started));
        publish(t);
      } else {
        if (kind !== 'end' || t.total !== t.bytes || t.hash.digestHex() !== value ||
            (t.expected && t.expected !== value)) throw new Error();
        if (t.sink) await t.sink.close();
        else t.result = new Blob(t.parts);
        t.parts = null;
        t.sha256 = value;
        stop(t, 'completed');
      }
    } catch {
      stop(t, 'failed', 'integrity_or_io');
    } finally {
      t.writing = false;
      pull(t);
    }
  }
  const api = {
    downloadFile,
    fileDownloads: () => [...tasks.values()].map(snapshot),
    downloadResult: id => tasks.get(id)?.result,
    forgetDownload(id) {
      if (running(tasks.get(id))) return false;
      return tasks.delete(id);
    },
    pauseDownload(id) {
      const t = tasks.get(id);
      if (!running(t)) return false;
      t.state = 'paused';
      t.speed = 0;
      publish(t);
      return true;
    },
    async resumeDownload(id) {
      const t = tasks.get(id);
      if (!t || t.state !== 'paused' || !valid(t)) return false;
      if (!t.key && !t.requesting) await start(t);
      else {
        t.state = t.pull ? 'receiving' : 'connecting';
        t.started = performance.now();
        t.base = t.bytes;
        publish(t);
        pull(t);
      }
      return running(t);
    },
    cancelDownload: id => stop(tasks.get(id), 'cancelled'),
  };
  return { api, ready, receive,
    disconnect(key, reason) {
      const t = find(key);
      if (!t) return;
      t.key = null;
      if (reason === 'revoked' || reason === 'denied') stop(t, 'failed', reason);
      else if (reason === 'cancelled') stop(t, 'cancelled');
      else stop(t, 'paused', 'disconnected');
    },
    close() {
      closed = true;
      for (const t of tasks.values()) stop(t, 'cancelled');
    },
  };
}
