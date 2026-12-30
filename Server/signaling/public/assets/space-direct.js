import { base64UrlDecode, base64UrlEncode } from './share-crypto.js';

const utf8 = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const label = 'downdone-space-direct-v1';
const grantFields = [
  'grant_id', 'space_id', 'access_generation', 'organizer_device_id', 'requester_device_id',
  'owner_device_id', 'item_id', 'content_version', 'transfer_id', 'issued_at_ms', 'expires_at_ms',
];
const maxCandidates = 128;
const failUnless = value => { if (!value) throw new Error('Invalid direct transfer'); };
const id = (value, max = 128) => typeof value === 'string' && value.trim() !== '' &&
  !/[|/\\\x00-\x1f\x7f]/.test(value) && !['.', '..'].includes(value) &&
  utf8.encode(value).length <= max && decoder.decode(utf8.encode(value)) === value;
const decimal = (s, max) => typeof s === 'string' && /^(0|[1-9][0-9]{0,19})$/.test(s) && BigInt(s) <= max;

function binary(s, n) {
  failUnless(typeof s === 'string' && s.length === Math.ceil(n * 4 / 3));
  const bytes = base64UrlDecode(s);
  failUnless(bytes.length === n && base64UrlEncode(bytes) === s);
  return bytes;
}

async function verify(publicKey, signature, bytes) {
  const key = await crypto.subtle.importKey('raw', binary(publicKey, 65),
    { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
  failUnless(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key, binary(signature, 64), bytes));
}

function checkGrant(g) {
  failUnless(g && Object.keys(g).length === grantFields.length + 1 &&
    grantFields.every(k => Object.hasOwn(g, k) && id(g[k], k === 'content_version' ? 256 : 128)) &&
    Object.hasOwn(g, 'signature_b64') && g.requester_device_id !== g.owner_device_id &&
    decimal(g.access_generation, 18446744073709551615n) &&
    decimal(g.issued_at_ms, 9223372036854775807n) && decimal(g.expires_at_ms, 9223372036854775807n));
  const duration = BigInt(g.expires_at_ms) - BigInt(g.issued_at_ms);
  failUnless(duration > 0n && duration <= 120000n);
  binary(g.signature_b64, 64);
}

// The caller independently checks room, role, generation, file, version and replay.
export async function verifyGrant(grant, organizerPublicKeyB64) {
  checkGrant(grant);
  const bytes = utf8.encode('DownDone-Space-Grant-v1\0' + grantFields.map(k => grant[k]).join('|'));
  await verify(organizerPublicKeyB64, grant.signature_b64, bytes);
}

function checkSignal(frame) {
  const fields = ['type', 'transfer_id', 'grant_id', 'kind', 'payload', 'signature_b64'];
  if (Object.hasOwn(frame, 'mid')) fields.push('mid');
  failUnless(Object.keys(frame).length === fields.length &&
    fields.every(k => Object.hasOwn(frame, k) && typeof frame[k] === 'string') &&
    frame.type === 'SPACE_TRANSFER_SIGNAL' && id(frame.transfer_id) && id(frame.grant_id));
  const { kind, payload, mid } = frame;
  failUnless(payload.length <= 32768 && !payload.includes('\0') && !/(^|\s)relay(\s|$)/i.test(payload) &&
    utf8.encode(JSON.stringify(frame)).length <= 32768);
  binary(frame.signature_b64, 64);
  if (kind === 'ice') {
    failUnless(payload.startsWith('candidate:') && !/[\r\n\u0085\u2028\u2029]/.test(payload) &&
      utf8.encode(payload).length <= 2048 && (mid === undefined || id(mid, 64)));
  } else {
    failUnless((kind === 'offer' || kind === 'answer') && mid === undefined &&
      payload.startsWith('v=0') && payload.includes('a=fingerprint:'));
  }
}

export function validateDirectSignal(frame) {
  try { checkSignal(frame); return true; } catch { return false; }
}

// Match Swift JSONEncoder.withoutEscapingSlashes, including the empty MID.
function signedBytes(grant, sender, kind, text, mid) {
  return utf8.encode(JSON.stringify(['dd-space-direct-v1', grant.signature_b64, sender, kind, text, mid ?? '']));
}

export async function verifyDirectSignal(frame, grant, senderId, senderPublicKeyB64) {
  checkSignal(frame);
  const requester = senderId === grant.requester_device_id;
  failUnless((requester || senderId === grant.owner_device_id) &&
    frame.grant_id === grant.grant_id && frame.transfer_id === grant.transfer_id &&
    (frame.kind === 'ice' || frame.kind === (requester ? 'offer' : 'answer')));
  await verify(senderPublicKeyB64, frame.signature_b64,
    signedBytes(grant, senderId, frame.kind, frame.payload, frame.mid));
}

function stunOnly(servers) {
  failUnless(Array.isArray(servers));
  return servers.map(server => {
    const raw = typeof server === 'string' ? server : server.urls;
    const urls = Array.isArray(raw) ? [...raw] : [raw];
    failUnless(server.username === undefined && server.credential === undefined && urls.length &&
      urls.every(s => typeof s === 'string' && /^stun:(?:[a-z0-9.-]+|\[[0-9a-f:]+\])(?::\d{1,5})?$/i.test(s)));
    return { urls };
  });
}

// Use only with an organizer-verified grant and the peer key from the trusted room.
export function createDirectLink({
  grant: input, selfId, peerPublicKeyB64, iceServers, sign, send, onReady, onFail, readChunk, onBlock,
  createPeer = config => new RTCPeerConnection(config),
}) {
  const grant = Object.freeze({ ...input });
  const requester = selfId === grant.requester_device_id;
  const peer = requester ? grant.owner_device_id : grant.requester_device_id;
  const challenge = crypto.randomUUID();
  let pc, channel, remoteChallenge, handshakeTimer, leaseTimer;
  let closed = false, ready = false, opened = false, remoteDescription = false;
  let nextOffset;
  let localCount = 0, remoteCount = 0, queued = 0;
  let chain = Promise.resolve();
  const pendingIce = [];

  function live() {
    const now = BigInt(Date.now());
    failUnless(!closed && now >= BigInt(grant.issued_at_ms) && now < BigInt(grant.expires_at_ms));
  }
  function close() {
    if (closed) return;
    closed = true;
    clearTimeout(handshakeTimer);
    clearTimeout(leaseTimer);
    pendingIce.length = 0;
    try { channel?.close(); } catch {}
    try { pc?.close(); } catch {}
  }
  function fail() {
    if (closed) return;
    close();
    onFail();
  }
  function enqueue(job) {
    if (closed) return;
    if (++queued > 2 * maxCandidates + 16) return fail();
    chain = chain.then(async () => {
      queued--;
      if (closed) return;
      live();
      await job();
    }).catch(fail);
  }
  async function emit(kind, payload, mid) {
    live();
    const signature = await sign(signedBytes(grant, selfId, kind, payload, mid));
    live();
    const frame = { type: 'SPACE_TRANSFER_SIGNAL', transfer_id: grant.transfer_id, grant_id: grant.grant_id,
      kind, payload, ...(mid != null ? { mid } : {}), signature_b64: signature };
    checkSignal(frame);
    failUnless(await send(frame) !== false);
  }
  function write(kind, text) {
    live();
    channel.send(utf8.encode(JSON.stringify([kind, text])));
  }
  function block(parts) {
    live();
    failUnless(ready && channel.readyState === 'open' && channel.bufferedAmount <= 65536);
    const frame = utf8.encode(JSON.stringify(parts));
    failUnless(frame.length <= 20480);
    channel.send(frame);
  }
  async function handleBlock(parts) {
    failUnless(Array.isArray(parts) && decimal(parts[1], BigInt(Number.MAX_SAFE_INTEGER)));
    const offset = Number(parts[1]);
    if (requester) {
      failUnless(parts.length === 3 && ['data', 'end'].includes(parts[0]) && typeof parts[2] === 'string');
      return onBlock(parts);
    }
    failUnless(parts.length === 2 && parts[0] === 'get' && (nextOffset === undefined || offset === nextOffset));
    const chunk = await readChunk(offset);
    if (chunk.data != null) {
      const bytes = atob(chunk.data);
      failUnless(bytes.length > 0 && bytes.length <= 12288 && btoa(bytes) === chunk.data);
      nextOffset = offset + bytes.length;
      block(['data', parts[1], chunk.data]);
    } else {
      failUnless(typeof chunk.sha256 === 'string' && /^[a-f0-9]{64}$/.test(chunk.sha256));
      nextOffset = -1;
      block(['end', parts[1], chunk.sha256]);
    }
  }
  async function message(data) {
    if (ready) return handleBlock(JSON.parse(decoder.decode(data)));
    failUnless(opened && !ready && data instanceof ArrayBuffer && data.byteLength <= 512);
    const parts = JSON.parse(decoder.decode(data));
    failUnless(Array.isArray(parts) && parts.length === 2 && typeof parts[1] === 'string');
    const [kind, text] = parts;
    if (kind === 'challenge') {
      failUnless(!remoteChallenge && /^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(text));
      remoteChallenge = text;
      const proof = await sign(signedBytes(grant, selfId, 'proof', text, challenge));
      binary(proof, 64);
      write('proof', proof);
    } else {
      failUnless(kind === 'proof' && remoteChallenge);
      await verify(peerPublicKeyB64, text, signedBytes(grant, peer, 'proof', challenge, remoteChallenge));
      live();
      failUnless(channel.readyState === 'open');
      clearTimeout(handshakeTimer);
      ready = true;
      await onReady();
    }
  }
  function attach(dc) {
    if (closed || channel || dc.label !== label || dc.ordered === false ||
        dc.maxRetransmits != null || dc.maxPacketLifeTime != null) {
      dc.close();
      return fail();
    }
    channel = dc;
    dc.binaryType = 'arraybuffer';
    dc.onclose = dc.onerror = fail;
    dc.onmessage = ({ data }) => {
      if (!(data instanceof ArrayBuffer) || data.byteLength > 20480 || queued >= 8 && data.byteLength > 512) return fail();
      enqueue(() => message(data));
    };
    dc.onopen = () => enqueue(() => {
      if (opened) return;
      opened = true;
      write('challenge', challenge);
    });
    if (dc.readyState === 'open') dc.onopen();
  }
  async function describe(kind) {
    const description = kind === 'offer' ? await pc.createOffer() : await pc.createAnswer();
    live();
    await pc.setLocalDescription(description);
    await emit(kind, description.sdp);
  }
  async function begin() {
    if (pc) return;
    checkGrant(grant);
    binary(peerPublicKeyB64, 65);
    failUnless(requester || selfId === grant.owner_device_id);
    leaseTimer = setTimeout(fail, Number(grant.expires_at_ms) - Date.now());
    handshakeTimer = setTimeout(fail, 15000);
    pc = createPeer({ iceServers: stunOnly(iceServers) });
    pc.onconnectionstatechange = () => {
      if (['failed', 'closed', 'disconnected'].includes(pc.connectionState)) fail();
    };
    pc.onicecandidate = ({ candidate }) => {
      if (!candidate?.candidate) return;
      if (++localCount > maxCandidates) return fail();
      enqueue(() => emit('ice', candidate.candidate, candidate.sdpMid));
    };
    pc.ondatachannel = ({ channel }) => attach(channel);
    if (requester) {
      attach(pc.createDataChannel(label, { ordered: true }));
      await describe('offer');
    }
  }
  return {
    start() { enqueue(begin); },
    pull(offset) {
      failUnless(requester && Number.isSafeInteger(offset) && offset >= 0);
      block(['get', String(offset)]);
    },
    receive(frame) {
      if (closed || frame?.transfer_id !== grant.transfer_id || frame?.grant_id !== grant.grant_id) return;
      if (!validateDirectSignal(frame)) return fail();
      const signal = { ...frame };
      enqueue(async () => {
        await verifyDirectSignal(signal, grant, peer, peerPublicKeyB64);
        live();
        await begin();
        live();
        if (signal.kind === 'ice') {
          failUnless(++remoteCount <= maxCandidates);
          const candidate = { candidate: signal.payload, sdpMid: signal.mid ?? '0' };
          if (remoteDescription) await pc.addIceCandidate(candidate);
          else pendingIce.push(candidate);
        } else {
          if (remoteDescription) return;
          await pc.setRemoteDescription({ type: signal.kind, sdp: signal.payload });
          remoteDescription = true;
          for (const candidate of pendingIce.splice(0)) {
            live();
            await pc.addIceCandidate(candidate);
          }
          live();
          if (!requester) await describe('answer');
        }
      });
    },
    close,
  };
}
