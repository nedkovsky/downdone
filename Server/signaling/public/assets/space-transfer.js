import { createDirectLink, verifyGrant } from './space-direct.js';

// Requester only. Never expose a byte stream until the file protocol is negotiated.
export function createTransferGuest(options) {
  const { spaceId, selfId, organizerId, organizerPublicKeyB64, status, owner } = options;
  const slots = new Map();
  let generation, closed = false, chain = Promise.resolve(), queued = 0;
  function send(frame) {
    try { return !closed && options.send(frame) !== false; } catch { return false; }
  }
  function control(name, fields = {}) {
    return send({ type: 'SPACE_TRANSFER_' + name, transfer_control_version: 1, ...fields });
  }
  function valid(slot) {
    const live = status(slot.item);
    return !closed && generation && slots.get(slot.id) === slot &&
      live?.isOriginalVerified && live.contentVersion === slot.version &&
      owner(slot.item) === slot.peer && (!slot.grant || Date.now() < Number(slot.grant.expires_at_ms));
  }
  function retire(slot, notify = true) {
    if (!slot || slots.get(slot.id) !== slot) return false;
    slots.delete(slot.id);
    clearTimeout(slot.timer);
    slot.link?.close();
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
    slot.timer = setTimeout(() => retire(slot), 15000);
    if (!control('REQUEST', { transfer_id: id, item_id: item, content_version: slot.version })) {
      retire(slot, false);
      return null;
    }
    return id;
  }
  async function process(frame, slot) {
    if (!valid(slot)) return retire(slot);
    if (frame.type === 'SPACE_TRANSFER_SIGNAL') {
      if (slot.link && frame.grant_id === slot.grant.grant_id) await slot.link.receive(frame);
      return;
    }
    if (frame.transfer_control_version !== 1) return;
    if (frame.type === 'SPACE_TRANSFER_ENDED') return retire(slot, false);
    if (frame.type === 'SPACE_TRANSFER_GRANT') {
      const g = frame.grant, key = frame.peer_public_key_b64;
      if (slot.grant || !key || (slot.peer === organizerId) !== (key === organizerPublicKeyB64) ||
          g.space_id !== spaceId || g.access_generation !== generation || g.requester_device_id !== selfId ||
          g.organizer_device_id !== organizerId || g.owner_device_id !== slot.peer ||
          g.item_id !== slot.item || g.content_version !== slot.version || g.transfer_id !== slot.id ||
          Date.now() < Number(g.issued_at_ms) || Date.now() >= Number(g.expires_at_ms)) return retire(slot);
      await verifyGrant(g, organizerPublicKeyB64);
      if (!valid(slot)) return retire(slot);
      slot.grant = Object.freeze({ ...g });
      slot.key = key;
      clearTimeout(slot.timer);
      slot.timer = setTimeout(() => retire(slot), Number(g.expires_at_ms) - Date.now());
    } else if (frame.type === 'SPACE_TRANSFER_CONNECT' && !slot.link && slot.grant &&
               frame.grant_id === slot.grant.grant_id && frame.peer_device_id === slot.peer) {
      slot.link = createDirectLink({
        grant: slot.grant, selfId, peerPublicKeyB64: slot.key, iceServers: options.iceServers,
        sign: options.sign, createPeer: options.createPeer,
        send: data => valid(slot) && send(data),
        onReady: () => { if (valid(slot)) slot.ready = true; else retire(slot); },
        onFail: () => retire(slot),
      });
      await slot.link.start();
    }
  }
  function receive(frame) {
    if (typeof frame?.type !== 'string' || !frame.type.startsWith('SPACE_TRANSFER_')) return false;
    const slot = slots.get(frame.transfer_id ?? frame.grant?.transfer_id);
    if (!slot) return true;
    if (queued >= 128) { retire(slot); return true; }
    queued++;
    chain = chain.then(() => process(frame, slot)).catch(() => retire(slot)).finally(() => { queued--; });
    return true;
  }
  return {
    configure, reconcile, receive, requestTransfer, cancelTransfer: id => retire(slots.get(id)),
    activeTransferGrants() { reconcile(); return [...slots.values()].flatMap(s => s.grant ? [s.grant] : []); },
    readyTransferIds() { reconcile(); return [...slots.values()].filter(s => s.ready).map(s => s.id); },
    close() { closed = true; for (const slot of slots.values()) retire(slot, false); },
  };
}
