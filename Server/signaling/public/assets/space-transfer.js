import { createDirectLink, verifyGrant } from './space-direct.js';

// Only adapters with a trusted local owner and an independent replay guard may accept inbound grants.
export function createTransferGuest(options) {
  const { spaceId, selfId, organizerId, organizerPublicKeyB64, status, owner } = options;
  const slots = new Map(), retired = new Map();
  let generation, closed = false, chain = Promise.resolve(), queued = 0;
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
  function retire(slot, notify = true) {
    if (!slot || slots.get(slot.id) !== slot) return false;
    slots.delete(slot.id);
    if (slot.inbound && slot.grant) retired.set(slot.id, Number(slot.grant.expires_at_ms));
    clearTimeout(slot.timer);
    detach(slot);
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
  function scheduleRenewal(slot, grant) {
    const expires = Number(grant.expires_at_ms);
    const lifetime = expires - Number(grant.issued_at_ms);
    const advance = Math.min(20000, Math.floor(lifetime / 5));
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
        if (!slot.inbound) scheduleRenewal(slot, grant);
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
    if (frame.type === 'SPACE_TRANSFER_ENDED') return retire(slot, false);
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
      slot.timer = setTimeout(() => retire(slot), 15000);
    }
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
    close() { closed = true; for (const slot of slots.values()) retire(slot, false); retired.clear(); },
  };
}
