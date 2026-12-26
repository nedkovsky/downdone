import { DEFAULT_SIGNALING_ORIGIN, base64UrlDecode, base64UrlEncode,
  utf8Encode, validateStunOnlyIceServers, zeroize } from './crypto.ts';
import type { StunIceServer } from './crypto.ts';

export interface HostDescriptor {
  spaceId: string; organizerDeviceId: string; organizerPublicKeyB64: string; expiresAtMs: number | null;
  inviteUrl: string; manualApproval: boolean;
}
export interface VerifiedJoin {
  requestId: string; peerId: string; displayName: string; inviteId: string; publicKeyB64: string;
  membership?: 'resume' | 'enroll'; signature?: string;
}
type Role = 'viewer' | 'member';
export interface HostPolicy {
  proof(spaceId: string, nonce: string, token: string | null): Promise<string>;
  describe(spaceId: string): Promise<HostDescriptor>;
  admit(spaceId: string, join: VerifiedJoin, manualDecision: boolean): Promise<Role>;
  disconnect(spaceId: string, peerId: string): Promise<void>;
}
export type SpaceHostEvent =
  | { type: 'ready'; inviteUrl: string; pin: string; iceServers: StunIceServer[] }
  | { type: 'pending'; requestId: string; displayName: string }
  | { type: 'admitted'; peerId: string; role: Role; publicKeyB64: string }
  | { type: 'left'; peerId: string; requestId: string }
  | { type: 'answer'; peerId: string; sdp: string }
  | { type: 'ice'; peerId: string; candidate: RTCIceCandidateInit }
  | { type: 'ended'; code: string };

function randomPin() {
  let n: number;
  do { n = crypto.getRandomValues(new Uint16Array(1))[0]; } while (n >= 60000);
  return String(n % 10000).padStart(4, '0');
}

// A single connection owns its pending decisions. Native policy owns membership and signing keys.
export async function startSpaceHost(
  spaceId: string, policy: HostPolicy, notify: (event: SpaceHostEvent) => void,
  transport = { post: fetch.bind(globalThis), socket: (url: string) => new WebSocket(url) },
) {
  const info = await policy.describe(spaceId);
  const link = new URL(info.inviteUrl);
  const inviteId = /^\?i=([\w-]{4,128})$/.exec(link.search)?.[1];
  if (info.spaceId !== spaceId || !/^[\w-]{8,128}$/.test(spaceId) || !inviteId ||
      link.origin !== DEFAULT_SIGNALING_ORIGIN || link.username || link.password ||
      link.pathname !== '/space/' + spaceId || !/^#[\w-]{43}$/.test(link.hash)) throw new Error('Invalid host invitation');
  const secret = base64UrlDecode(link.hash.slice(1));
  if (base64UrlEncode(secret) !== link.hash.slice(1)) throw new Error('Invalid invite key');
  const inviteKey = await crypto.subtle.importKey('raw', secret, 'AES-GCM', false, ['decrypt'])
    .finally(() => zeroize(secret));
  const { organizerDeviceId, organizerPublicKeyB64, expiresAtMs } = info;
  const response = await transport.post(link.origin + '/api/v1/spaces', {
    method: 'POST', redirect: 'error', credentials: 'omit', cache: 'no-store',
    signal: AbortSignal.timeout(15000), headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ spaceId, organizerDeviceId, organizerPublicKeyB64, expiresAtMs }),
  });
  const room = await response.json();
  const existing = response.status === 409 && room.error === 'SPACE_EXISTS';
  if (!existing && (response.status !== 201 || room.spaceId !== spaceId ||
      typeof room.hostToken !== 'string' || !/^[\w-]{43}$/.test(room.hostToken))) {
    throw new Error('Cannot register space');
  }
  let token: string | null = existing ? null : room.hostToken;
  room.hostToken = '';
  const ws = transport.socket('wss://' + link.host + '/ws/v1/spaces');
  let pin = randomPin();
  let phase: 'challenge' | 'auth' | 'ready' | 'ended' = 'challenge';
  let failures: number[] = [];
  const pending = new Map<string, VerifiedJoin>();
  const allowed = new Map<string, VerifiedJoin>();
  const timer = setTimeout(() => end('TIMEOUT'), 30000);

  function send(fields: Record<string, unknown>) {
    if (phase !== 'ended') ws.send(JSON.stringify({ ...fields, spaceId }));
  }
  function release(join: VerifiedJoin) {
    if (!join.membership) void policy.disconnect(spaceId, join.peerId).catch(() => end('STORE_FAILED'));
  }
  function end(code: string) {
    if (phase === 'ended') return;
    phase = 'ended';
    clearTimeout(timer);
    pin = '';
    token = null;
    pending.clear();
    for (const join of allowed.values()) release(join);
    allowed.clear();
    ws.close();
    notify({ type: 'ended', code });
  }
  function deny({ peerId, requestId }: VerifiedJoin) {
    send({ type: 'SPACE_DENY_PEER', peerId, requestId });
  }
  async function verify(join: VerifiedJoin, proof: unknown) {
    if (join.membership === 'resume') return join.inviteId === 'resume';
    const now = Date.now();
    failures = failures.filter(t => t > now - 60000);
    if (failures.length >= 10 || join.inviteId !== inviteId || typeof proof !== 'string' ||
        !/^[\w-]{43}$/.test(proof)) return false;
    const data = base64UrlDecode(proof);
    const aad = utf8Encode(`dd-space-pin-v1:${spaceId}:${inviteId}:${join.requestId}:${join.peerId}:${join.publicKeyB64}`);
    try {
      const clear = new Uint8Array(await crypto.subtle.decrypt({
        name: 'AES-GCM', iv: data.slice(0, 12), additionalData: aad,
      }, inviteKey, data.slice(12)));
      const correct = clear.length === 4 && clear.every((digit, i) => digit === pin.charCodeAt(i));
      zeroize(clear);
      if (!correct) failures.push(now);
      return correct;
    } catch { return false; }
  }
  async function admit(join: VerifiedJoin, manualDecision: boolean) {
    let role: Role;
    try { role = await policy.admit(spaceId, join, manualDecision); }
    catch { return deny(join); }
    if (phase !== 'ready') return release(join);
    if (role !== 'viewer' && role !== 'member') return end('INVALID_ROLE');
    const { peerId, publicKeyB64, requestId } = join;
    allowed.set(peerId, join);
    send({ type: 'SPACE_ADMIT_PEER', peerId, requestId, role });
    notify({ type: 'admitted', peerId, publicKeyB64, role });
  }

  async function validAnswer(join: VerifiedJoin, sdp: unknown, signature: unknown) {
    if (typeof sdp !== 'string' || typeof signature !== 'string' || !/^[\w-]{86}$/.test(signature)) return false;
    try {
      const publicKey = await crypto.subtle.importKey('raw', base64UrlDecode(join.publicKeyB64),
        { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
      const message = utf8Encode(`dd-space-answer-v1:${spaceId}:${join.requestId}:${join.peerId}:${sdp}`);
      return await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, publicKey, base64UrlDecode(signature), message);
    } catch { return false; }
  }

  async function receive(data: unknown) {
    if (phase === 'ended') return;
    if (typeof data !== 'string' || data.length > 131072) return end('INVALID_MESSAGE');
    const msg = JSON.parse(data);
    if (msg.spaceId !== undefined && msg.spaceId !== spaceId) return end('CROSS_SPACE');
    if (msg.type === 'ERROR') return end('SIGNALING_ERROR');
    if (phase === 'challenge') {
      if (msg.type !== 'CHALLENGE' || typeof msg.nonce !== 'string' || !/^[a-f0-9]{64}$/.test(msg.nonce)) return end('INVALID_CHALLENGE');
      phase = 'auth';
      const proof = await policy.proof(spaceId, msg.nonce, token);
      token = null;
      return send({ type: 'SPACE_AUTH_HOST', proof });
    }
    if (phase === 'auth') {
      if (msg.type !== 'SPACE_HOST_OK' || msg.spaceId !== spaceId || msg.organizerDeviceId !== organizerDeviceId) {
        return end('HOST_AUTH_FAILED');
      }
      const iceServers = Array.isArray(msg.iceServers) && msg.iceServers.length === 0
        ? [] : validateStunOnlyIceServers(msg.iceServers);
      clearTimeout(timer);
      phase = 'ready';
      return notify({ type: 'ready', inviteUrl: info.inviteUrl, pin, iceServers });
    }
    const { requestId, peerId, inviteId, publicKeyB64, displayName, membership, signature, fromPeerId } = msg;
    switch (msg.type) {
      case 'SPACE_JOIN_REQUEST': {
        const join = { requestId, peerId, inviteId, publicKeyB64, displayName, membership, signature };
        if (!await verify(join, msg.proof)) return deny(join);
        if (info.manualApproval && membership !== 'resume') {
          pending.set(requestId, join);
          send({ type: 'SPACE_APPROVAL_PENDING', requestId, peerId });
          notify({ type: 'pending', requestId, displayName });
        } else await admit(join, false);
        break;
      }
      case 'SPACE_PEER_LEFT': {
        pending.delete(requestId);
        const join = allowed.get(peerId);
        if (join && join.requestId === requestId) { allowed.delete(peerId); release(join); }
        notify({ type: 'left', requestId, peerId });
        break;
      }
      case 'SPACE_ANSWER': {
        const join = allowed.get(fromPeerId);
        if (join && await validAnswer(join, msg.sdp, msg.signature) && allowed.get(fromPeerId) === join) {
          notify({ type: 'answer', peerId: fromPeerId, sdp: msg.sdp });
        }
        break;
      }
      case 'SPACE_ICE_CANDIDATE':
        if (allowed.has(fromPeerId)) notify({ type: 'ice', peerId: fromPeerId, candidate: {
          candidate: msg.candidate, sdpMid: msg.sdpMid, sdpMLineIndex: msg.sdpMLineIndex,
        } });
        break;
      case 'SPACE_PAUSED': case 'SPACE_SAVED': case 'SPACE_CLOSED': case 'SPACE_EXPIRED':
        end(msg.type);
    }
  }
  let queue = Promise.resolve();
  ws.onmessage = ({ data }) => { queue = queue.then(() => receive(data)).catch(() => end('INVALID_MESSAGE')); };
  ws.onclose = () => end('DISCONNECTED');
  ws.onerror = () => end('CONNECTION_FAILED');
  function relay(peerId: string, payload: Record<string, unknown>) {
    if (phase !== 'ready' || !allowed.has(peerId)) throw new Error('Not admitted');
    send({ ...payload, toPeerId: peerId });
  }
  return {
    close: () => end('CANCELLED'),
    revoke(peerId: string) {
      const join = allowed.get(peerId);
      if (!join) return;
      allowed.delete(peerId);
      notify({ type: 'left', peerId, requestId: join.requestId });
      send({ type: 'SPACE_REVOKE_PEER', peerId });
    },
    decide(requestId: string, approve: boolean) {
      queue = queue.then(async () => {
        const join = pending.get(requestId);
        if (!join) return;
        pending.delete(requestId);
        if (approve) await admit(join, true);
        else deny(join);
      }).catch(() => end('DECISION_FAILED'));
      return queue;
    },
    offer: (peerId: string, sdp: string) => relay(peerId, { type: 'SPACE_OFFER', sdp }),
    sendIce: (peerId: string, { candidate, sdpMid, sdpMLineIndex }: RTCIceCandidateInit) =>
      relay(peerId, { type: 'SPACE_ICE_CANDIDATE', candidate, sdpMid, sdpMLineIndex }),
  };
}
