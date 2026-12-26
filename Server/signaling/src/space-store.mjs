import crypto from 'node:crypto';
import { sha256Buffer } from './session-store.mjs';

export const DEFAULT_MAX_SPACES = 256;
export const DEFAULT_MAX_SPACES_PER_IP = 16;
export const DEFAULT_MAX_SPACE_PARTICIPANTS = 32;
export const DEFAULT_SPACE_TOMBSTONE_CAP = 4096;

const SPACE_ID_RE = /^[A-Za-z0-9_-]{8,128}$/;
const DEVICE_ID_RE = /^[A-Za-z0-9_.:-]{4,128}$/;
const PUBKEY_B64_RE = /^[A-Za-z0-9_-]{40,128}$/;
const HEX_64_RE = /^[0-9a-fA-F]{64}$/;
const VALID_MEMBER_ROLES = new Set(['member', 'viewer']);

function timingSafeHexEqual(expectedBuf, providedHex) {
  if (typeof providedHex !== 'string' || !HEX_64_RE.test(providedHex)) {
    return false;
  }
  const providedBuf = Buffer.from(providedHex, 'hex');
  if (providedBuf.length !== expectedBuf.length) {
    return false;
  }
  return crypto.timingSafeEqual(expectedBuf, providedBuf);
}

function makeSpaceTag(spaceId) {
  return crypto.createHash('sha256').update(spaceId, 'utf8').digest('hex').slice(0, 8);
}

function sanitizeDisplayName(name) {
  if (typeof name !== 'string') return '';
  let clean = '';
  for (const ch of name.trim()) {
    const code = ch.codePointAt(0);
    if (code >= 0x20 && code !== 0x7f) {
      clean += ch;
    }
  }
  if (clean.length === 0) return '';
  if (Buffer.byteLength(clean, 'utf8') <= 128) return clean;
  let out = '';
  let bytes = 0;
  for (const ch of clean) {
    const b = Buffer.byteLength(ch, 'utf8');
    if (bytes + b > 128) break;
    bytes += b;
    out += ch;
  }
  return out;
}

/**
 * Ephemeral in-memory room registry for Shared Spaces signaling.
 * Stores NO catalog items, notes, file metadata, previews, or invite secrets.
 */
export class SpaceStore {
  constructor(options = {}) {
    this.maxSpaces = options.maxSpaces ?? DEFAULT_MAX_SPACES;
    this.maxSpacesPerIp = options.maxSpacesPerIp ?? DEFAULT_MAX_SPACES_PER_IP;
    this.maxParticipants = options.maxParticipants ?? DEFAULT_MAX_SPACE_PARTICIPANTS;
    this.maxTombstones = options.maxTombstones ?? DEFAULT_SPACE_TOMBSTONE_CAP;
    this.now = options.now ?? (() => Date.now());
    this.onEvent = options.onEvent ?? (() => {});

    /** @type {Map<string, object>} */
    this.rooms = new Map();
    // Fence sockets challenged before the last session transition, even if
    // they had not yet announced a room when the old sockets were detached.
    this.sessionEpoch = 0;
    /** @type {Map<string, { closedAt: number, reason: string }>} */
    this.closedTombstones = new Map();
    /** @type {Map<string, number>} */
    this._activeByIp = new Map();
  }

  activeRoomCount() {
    return this.rooms.size;
  }

  createRoom({ spaceId, organizerDeviceId, organizerPublicKeyB64, expiresAtMs = null, clientIp = 'unknown' } = {}) {
    const now = this.now();
    this.sweep(now);

    if (typeof spaceId !== 'string' || !SPACE_ID_RE.test(spaceId)) {
      return { ok: false, code: 'INVALID_SPACE_ID', message: 'Invalid spaceId format' };
    }
    if (typeof organizerDeviceId !== 'string' || !DEVICE_ID_RE.test(organizerDeviceId)) {
      return { ok: false, code: 'INVALID_DEVICE_ID', message: 'Invalid organizerDeviceId' };
    }
    if (typeof organizerPublicKeyB64 !== 'string' || !PUBKEY_B64_RE.test(organizerPublicKeyB64)) {
      return { ok: false, code: 'INVALID_PUBLIC_KEY', message: 'Invalid organizerPublicKeyB64' };
    }
    if (expiresAtMs !== null) {
      if (typeof expiresAtMs !== 'number' || !Number.isFinite(expiresAtMs) || expiresAtMs <= now) {
        return { ok: false, code: 'INVALID_EXPIRY', message: 'expiresAtMs must be null or a future timestamp' };
      }
    }

    if (this.closedTombstones.has(spaceId)) {
      return { ok: false, code: 'SPACE_CLOSED', message: 'Space has been permanently closed' };
    }
    if (this.rooms.has(spaceId)) {
      return { ok: false, code: 'SPACE_EXISTS', message: 'Space already exists' };
    }
    if (this.rooms.size >= this.maxSpaces) {
      return { ok: false, code: 'CAPACITY_EXCEEDED', message: 'Space room capacity reached' };
    }
    const ipCount = this._activeByIp.get(clientIp) ?? 0;
    if (ipCount >= this.maxSpacesPerIp) {
      return { ok: false, code: 'SPACE_QUOTA_EXCEEDED', message: 'Per-IP space limit reached' };
    }

    const hostToken = crypto.randomBytes(32).toString('base64url');
    const hostTokenHash = sha256Buffer(hostToken);
    const spaceTag = makeSpaceTag(spaceId);

    const room = {
      spaceId,
      spaceTag,
      clientIp,
      createdAt: now,
      expiresAtMs,
      organizerDeviceId,
      organizerPublicKeyB64,
      hostTokenHash,
      hostSocket: null,
      /** @type {Map<string, { peerId: string, publicKeyB64: string, displayName: string, inviteId: string, isGuest: boolean, status: 'pending'|'admitted', role: 'member'|'viewer', ws: object }>} */
      peers: new Map(),
      state: 'active',
      sessionEpoch: ++this.sessionEpoch,
    };

    this.rooms.set(spaceId, room);
    this._activeByIp.set(clientIp, ipCount + 1);
    this.onEvent('space_room_created', { spaceTag, hasExpiry: expiresAtMs !== null });

    return {
      ok: true,
      spaceId,
      hostToken,
      expiresAtMs,
    };
  }

  getRoomStatus(spaceId) {
    if (typeof spaceId !== 'string' || !SPACE_ID_RE.test(spaceId)) {
      return { state: 'not_found', organizerOnline: false };
    }
    if (this.closedTombstones.has(spaceId)) {
      return { state: 'closed', organizerOnline: false };
    }
    const room = this.rooms.get(spaceId);
    if (!room) {
      return { state: 'not_found', organizerOnline: false };
    }
    const now = this.now();
    if (this._checkExpiration(room, now)) {
      return { state: 'expired', organizerOnline: false };
    }
    return {
      state: room.state,
      organizerOnline: Boolean(room.hostSocket && !room.hostSocket.closed),
    };
  }

  changeRoom(spaceId, hostToken, action) {
    if (typeof spaceId !== 'string' || !SPACE_ID_RE.test(spaceId)) {
      return { ok: false, code: 'SPACE_NOT_FOUND' };
    }
    const room = this.rooms.get(spaceId);
    if (!room) {
      if (this.closedTombstones.has(spaceId)) {
        return action === 'delete' ? { ok: true, state: 'closed' } : { ok: false, code: 'SPACE_CLOSED' };
      }
      return { ok: false, code: 'SPACE_NOT_FOUND' };
    }
    if (typeof hostToken !== 'string' || hostToken.length === 0) {
      return { ok: false, code: 'UNAUTHORIZED' };
    }
    const providedHash = sha256Buffer(hostToken);
    if (!crypto.timingSafeEqual(providedHash, room.hostTokenHash)) {
      return { ok: false, code: 'UNAUTHORIZED' };
    }
    const now = this.now();
    if (action === 'delete') {
      this._terminateRoom(room, 'closed_by_organizer', now, true);
      return { ok: true, state: 'closed' };
    }
    if (this._checkExpiration(room, now)) {
      return { ok: false, code: 'SPACE_EXPIRED' };
    }

    // Retries must not disconnect a freshly authenticated host.
    if (action === 'pause' && room.state === 'active') {
      room.state = 'paused';
      room.sessionEpoch = ++this.sessionEpoch;
      this._disconnectAll(room, 'SPACE_PAUSED', 4011, 'paused_by_organizer');
    } else if (action === 'reopen' && room.state === 'paused') {
      room.state = 'active';
      room.sessionEpoch = ++this.sessionEpoch;
    } else if (action === 'save' && room.expiresAtMs !== null) {
      // Saving a paused board does not implicitly reopen it. All peers
      // reauthenticate against the organizer's new membership policy.
      room.expiresAtMs = null;
      room.sessionEpoch = ++this.sessionEpoch;
      this._disconnectAll(room, 'SPACE_SAVED', 4012, 'temporary_board_saved');
    }
    return { ok: true, state: room.state, expiresAtMs: room.expiresAtMs };
  }

  closeRoom(spaceId, hostToken) {
    return this.changeRoom(spaceId, hostToken, 'delete');
  }

  authenticateHost(spaceId, nonce, proofHex, ws, epoch = this.sessionEpoch) {
    if (typeof spaceId !== 'string' || !SPACE_ID_RE.test(spaceId)) {
      return { ok: false, code: 'SPACE_NOT_FOUND', message: 'Invalid spaceId' };
    }
    if (this.closedTombstones.has(spaceId)) {
      return { ok: false, code: 'SPACE_CLOSED', message: 'Space was closed' };
    }
    const room = this.rooms.get(spaceId);
    if (!room) {
      return { ok: false, code: 'SPACE_NOT_FOUND', message: 'Space room not found' };
    }
    const now = this.now();
    if (this._checkExpiration(room, now)) {
      return { ok: false, code: 'SPACE_EXPIRED', message: 'Space has expired' };
    }

    if (room.state === 'paused') {
      return { ok: false, code: 'SPACE_PAUSED', message: 'Space is paused' };
    }
    if (epoch < room.sessionEpoch) {
      return { ok: false, code: 'STALE_SESSION', message: 'Reconnect to the current session' };
    }
    const expected = crypto
      .createHmac('sha256', room.hostTokenHash)
      .update(`dd-space-host-v1:${spaceId}:${nonce}`, 'utf8')
      .digest();
    if (!timingSafeHexEqual(expected, proofHex)) {
      return { ok: false, code: 'INVALID_AUTH', message: 'Invalid host authentication proof' };
    }

    const prevHost = room.hostSocket;
    room.hostSocket = ws;
    if (prevHost && prevHost !== ws) {
      this._cancelPending(room);
      if (!prevHost.closed) prevHost.close(4009, 'HOST_REPLACED');
    }

    for (const peer of room.peers.values()) {
      if (peer.status === 'admitted' && !peer.ws.closed) {
        peer.ws.sendJson({ type: 'SPACE_ORGANIZER_STATUS', spaceId, online: true });
      }
    }

    this.onEvent('space_host_authenticated', { spaceTag: room.spaceTag });
    return {
      ok: true,
      room,
      pendingPeers: Array.from(room.peers.values())
        .filter((p) => p.status === 'pending')
        .map((p) => ({
          peerId: p.peerId,
          publicKeyB64: p.publicKeyB64,
          displayName: p.displayName,
          inviteId: p.inviteId,
          isGuest: p.isGuest,
        })),
      admittedPeers: Array.from(room.peers.values())
        .filter((p) => p.status === 'admitted')
        .map((p) => ({
          peerId: p.peerId,
          publicKeyB64: p.publicKeyB64,
          displayName: p.displayName,
          role: p.role,
          isGuest: p.isGuest,
        })),
    };
  }

  requestJoin(spaceId, { deviceId, publicKeyB64, displayName, inviteId, nonce, proof, membership, signature, isGuest = false }, ws, epoch = this.sessionEpoch) {
    if (typeof spaceId !== 'string' || !SPACE_ID_RE.test(spaceId)) {
      return { ok: false, code: 'SPACE_NOT_FOUND', message: 'Invalid spaceId' };
    }
    if (this.closedTombstones.has(spaceId)) {
      return { ok: false, code: 'SPACE_CLOSED', message: 'Space has been closed' };
    }
    const room = this.rooms.get(spaceId);
    if (!room) {
      return { ok: false, code: 'SPACE_NOT_FOUND', message: 'Space room not found' };
    }
    const now = this.now();
    if (this._checkExpiration(room, now)) {
      return { ok: false, code: 'SPACE_EXPIRED', message: 'Space has expired' };
    }
    if (room.state === 'paused') {
      return { ok: false, code: 'SPACE_PAUSED', message: 'Space is paused' };
    }
    if (epoch < room.sessionEpoch) {
      return { ok: false, code: 'STALE_SESSION', message: 'Reconnect to the current session' };
    }
    if (!room.hostSocket || room.hostSocket.closed) {
      return { ok: false, code: 'ORGANIZER_OFFLINE', message: 'Organizer is offline' };
    }
    if (typeof deviceId !== 'string' || !DEVICE_ID_RE.test(deviceId) || deviceId === room.organizerDeviceId) {
      return { ok: false, code: 'INVALID_DEVICE_ID', message: 'Invalid participant deviceId' };
    }
    if (typeof publicKeyB64 !== 'string' || !PUBKEY_B64_RE.test(publicKeyB64)) {
      return { ok: false, code: 'INVALID_PUBLIC_KEY', message: 'Invalid participant public key' };
    }
    const cleanName = sanitizeDisplayName(displayName);
    if (!cleanName) {
      return { ok: false, code: 'INVALID_DISPLAY_NAME', message: 'Invalid displayName' };
    }
    const cleanInviteId = typeof inviteId === 'string' && inviteId.length <= 128 ? inviteId : '';
    if (!cleanInviteId) {
      return { ok: false, code: 'INVALID_INVITE_ID', message: 'Missing inviteId' };
    }

    if (membership !== undefined && (!['enroll', 'resume'].includes(membership) ||
        typeof signature !== 'string' || !/^[A-Za-z0-9_-]{86}$/.test(signature))) {
      return { ok: false, code: 'INVALID_MEMBERSHIP', message: 'Invalid device request' };
    }
    const existing = room.peers.get(deviceId);
    if (!existing && room.peers.size + 1 >= this.maxParticipants) {
      return { ok: false, code: 'PARTICIPANT_LIMIT_REACHED', message: 'Space participant limit reached' };
    }

    if (existing) {
      return { ok: false, code: 'DEVICE_IN_USE', message: 'Device already connected' };
    }

    const peer = {
      peerId: deviceId,
      requestId: nonce,
      publicKeyB64,
      displayName: cleanName,
      inviteId: cleanInviteId,
      isGuest: Boolean(isGuest),
      status: 'pending',
      role: 'viewer',
      ws,
    };
    room.peers.set(deviceId, peer);

    room.hostSocket.sendJson({
      type: 'SPACE_JOIN_REQUEST',
      ...(membership ? { membership, signature } : {}),
      requestId: nonce,
      proof: typeof proof === 'string' && /^[A-Za-z0-9_-]{43}$/.test(proof) ? proof : null,
      spaceId,
      peerId: peer.peerId,
      publicKeyB64: peer.publicKeyB64,
      displayName: peer.displayName,
      inviteId: peer.inviteId,
      isGuest: peer.isGuest,
    });

    this.onEvent('space_join_requested', { spaceTag: room.spaceTag, isGuest: peer.isGuest });
    return { ok: true, room, peer };
  }

  notifyApprovalPending(spaceId, hostWs, peerId, requestId) {
    const room = this.rooms.get(spaceId);
    if (!room || room.hostSocket !== hostWs) {
      return { ok: false, code: 'FORBIDDEN', message: 'Only organizer host can request approval' };
    }
    if (this._checkExpiration(room, this.now())) {
      return { ok: false, code: 'SPACE_EXPIRED', message: 'Space has expired' };
    }
    const peer = room.peers.get(peerId);
    if (!peer || peer.status !== 'pending' || !requestId || requestId !== peer.requestId || peer.ws.closed) {
      return { ok: false, code: 'STALE_REQUEST', message: 'Join request is no longer current' };
    }
    peer.ws.sendJson({ type: 'SPACE_APPROVAL_PENDING', spaceId, peerId, requestId });
    return { ok: true };
  }

  admitPeer(spaceId, hostWs, peerId, role = 'viewer', requestId) {
    const room = this.rooms.get(spaceId);
    if (!room || room.hostSocket !== hostWs) {
      return { ok: false, code: 'FORBIDDEN', message: 'Only organizer host can admit peers' };
    }
    const now = this.now();
    if (this._checkExpiration(room, now)) {
      return { ok: false, code: 'SPACE_EXPIRED', message: 'Space has expired' };
    }
    const normalizedRole = VALID_MEMBER_ROLES.has(role) ? role : 'viewer';
    const peer = room.peers.get(peerId);
    if (!peer) {
      return { ok: false, code: 'PEER_NOT_FOUND', message: 'Pending peer not found' };
    }

    if (peer.status !== 'pending' || !requestId || peer.requestId !== requestId) {
      return { ok: false, code: 'STALE_REQUEST', message: 'Join request is no longer current' };
    }
    peer.status = 'admitted';
    peer.role = normalizedRole;

    const admittedList = [
      {
        peerId: room.organizerDeviceId,
        publicKeyB64: room.organizerPublicKeyB64,
        role: 'organizer',
      },
      ...Array.from(room.peers.values())
        .filter((p) => p.status === 'admitted')
        .map((p) => ({
          peerId: p.peerId,
          publicKeyB64: p.publicKeyB64,
          displayName: p.displayName,
          role: p.role,
        })),
    ];

    if (!peer.ws.closed) {
      peer.ws.sendJson({
        type: 'SPACE_ADMITTED',
        spaceId,
        peerId: peer.peerId,
        role: peer.role,
        organizerDeviceId: room.organizerDeviceId,
        organizerPublicKeyB64: room.organizerPublicKeyB64,
        peers: admittedList,
      });
    }

    for (const other of room.peers.values()) {
      if (other.peerId !== peer.peerId && other.status === 'admitted' && !other.ws.closed) {
        other.ws.sendJson({
          type: 'SPACE_PEER_JOINED',
          spaceId,
          peerId: peer.peerId,
          publicKeyB64: peer.publicKeyB64,
          displayName: peer.displayName,
          role: peer.role,
        });
      }
    }

    this.onEvent('space_peer_admitted', { spaceTag: room.spaceTag, role: peer.role });
    return { ok: true, peer };
  }

  denyOrRevokePeer(spaceId, hostWs, peerId, reason = 'access_denied', requestId, revoke) {
    const room = this.rooms.get(spaceId);
    if (!room || room.hostSocket !== hostWs) {
      return { ok: false, code: 'FORBIDDEN', message: 'Only organizer host can deny or revoke peers' };
    }
    const peer = room.peers.get(peerId);
    if (!peer) {
      return { ok: false, code: 'PEER_NOT_FOUND', message: 'Peer not found' };
    }
    const wasAdmitted = peer.status === 'admitted';
    if (wasAdmitted !== revoke || (!revoke && (!requestId || requestId !== peer.requestId))) {
      return { ok: false, code: 'STALE_REQUEST', message: 'Join request is no longer current' };
    }
    room.peers.delete(peerId);

    if (!peer.ws.closed) {
      peer.ws.sendJson({
        type: 'SPACE_ACCESS_DENIED',
        spaceId,
        reason: String(reason || 'access_denied').slice(0, 64),
      });
      peer.ws.close(4003, 'ACCESS_DENIED');
    }

    if (wasAdmitted) {
      for (const other of room.peers.values()) {
        if (other.status === 'admitted' && !other.ws.closed) {
          other.ws.sendJson({
            type: 'SPACE_PEER_REVOKED',
            spaceId,
            peerId,
            reason: String(reason || 'access_denied').slice(0, 64),
          });
        }
      }
    }

    this.onEvent('space_peer_denied_or_revoked', { spaceTag: room.spaceTag, wasAdmitted });
    return { ok: true };
  }

  relaySignal(spaceId, fromPeerId, fromWs, payload) {
    const room = this.rooms.get(spaceId);
    if (!room) {
      return { ok: false, code: 'SPACE_NOT_FOUND', message: 'Space room not found' };
    }
    const now = this.now();
    if (this._checkExpiration(room, now)) {
      return { ok: false, code: 'SPACE_EXPIRED', message: 'Space has expired' };
    }

    const isHost = room.hostSocket === fromWs && fromPeerId === room.organizerDeviceId;
    const senderPeer = isHost ? null : room.peers.get(fromPeerId);
    if (!isHost) {
      if (!senderPeer || senderPeer.ws !== fromWs || senderPeer.status !== 'admitted') {
        return { ok: false, code: 'NOT_ADMITTED', message: 'Sender is not admitted to this space' };
      }
    }

    const toPeerId = payload.toPeerId;
    if (typeof toPeerId !== 'string' || toPeerId === fromPeerId) {
      return { ok: false, code: 'INVALID_TARGET_PEER', message: 'Invalid target peerId' };
    }

    let targetWs = null;
    if (toPeerId === room.organizerDeviceId) {
      targetWs = room.hostSocket;
    } else {
      const targetPeer = room.peers.get(toPeerId);
      if (!targetPeer || targetPeer.status !== 'admitted') {
        return { ok: false, code: 'TARGET_NOT_ADMITTED', message: 'Target peer is not admitted' };
      }
      targetWs = targetPeer.ws;
    }

    if (!targetWs || targetWs.closed) {
      return { ok: false, code: 'PEER_OFFLINE', message: 'Target peer is offline' };
    }

    targetWs.sendJson({
      ...payload,
      spaceId,
      fromPeerId,
      toPeerId,
    });
    return { ok: true, spaceTag: room.spaceTag };
  }

  _cancelPending(room) {
    for (const [id, peer] of room.peers) {
      if (peer.status !== 'pending') continue;
      room.peers.delete(id);
      if (!peer.ws.closed) peer.ws.close(4009, 'ORGANIZER_OFFLINE');
    }
  }

  handleDisconnect(spaceId, role, peerId, ws) {
    const room = this.rooms.get(spaceId);
    if (!room) return;
    if (role === 'host' && room.hostSocket === ws) {
      room.hostSocket = null;
      this._cancelPending(room);
      for (const peer of room.peers.values()) {
        if (peer.status === 'admitted' && !peer.ws.closed) {
          peer.ws.sendJson({ type: 'SPACE_ORGANIZER_STATUS', spaceId, online: false });
        }
      }
      return;
    }
    if (peerId) {
      const peer = room.peers.get(peerId);
      if (peer && peer.ws === ws) {
        const wasAdmitted = peer.status === 'admitted';
        room.peers.delete(peerId);
        if (room.hostSocket && !room.hostSocket.closed) {
          room.hostSocket.sendJson({ type: 'SPACE_PEER_LEFT', spaceId, peerId, requestId: peer.requestId });
        }
        if (wasAdmitted) {
          for (const other of room.peers.values()) {
            if (other.status === 'admitted' && !other.ws.closed) {
              other.ws.sendJson({ type: 'SPACE_PEER_LEFT', spaceId, peerId });
            }
          }
        }
      }
    }
  }

  sweep(now = this.now()) {
    for (const room of Array.from(this.rooms.values())) {
      this._checkExpiration(room, now);
    }
  }

  shutdown() {
    for (const room of this.rooms.values()) {
      if (room.hostTokenHash) room.hostTokenHash.fill(0);
    }
    this.rooms.clear();
    this._activeByIp.clear();
  }

  _checkExpiration(room, now) {
    if (room.expiresAtMs !== null && now >= room.expiresAtMs) {
      this._terminateRoom(room, 'space_expired', now, false);
      return true;
    }
    return false;
  }

  _terminateRoom(room, reason, now, recordTombstone) {
    if (!this.rooms.has(room.spaceId)) return;
    this.rooms.delete(room.spaceId);
    const prevIpCount = this._activeByIp.get(room.clientIp) ?? 0;
    if (prevIpCount <= 1) {
      this._activeByIp.delete(room.clientIp);
    } else {
      this._activeByIp.set(room.clientIp, prevIpCount - 1);
    }

    if (room.hostTokenHash) {
      room.hostTokenHash.fill(0);
    }

    const closeCode = recordTombstone ? 4010 : 4002;
    const msgType = recordTombstone ? 'SPACE_CLOSED' : 'SPACE_EXPIRED';
    this._disconnectAll(room, msgType, closeCode, reason);

    if (recordTombstone) {
      this.closedTombstones.set(room.spaceId, { closedAt: now, reason });
      while (this.closedTombstones.size > this.maxTombstones) {
        const oldestKey = this.closedTombstones.keys().next().value;
        this.closedTombstones.delete(oldestKey);
      }
    }

    this.onEvent('space_room_terminated', { spaceTag: room.spaceTag, reason });
  }

  _disconnectAll(room, type, code, reason) {
    // Detach before close callbacks run so an older session cannot affect a new one.
    const sockets = [room.hostSocket, ...Array.from(room.peers.values(), (peer) => peer.ws)];
    room.hostSocket = null;
    room.peers.clear();
    for (const ws of sockets) {
      if (!ws || ws.closed) continue;
      ws.sendJson({ type, spaceId: room.spaceId, reason });
      ws.close(code, type);
    }
  }
}
