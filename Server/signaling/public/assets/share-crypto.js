/**
 * DownDone-P2P-v1 WebCrypto primitives and wire codec.
 * Zero dependencies. Compatible with both modern Browsers and Node.js 20+ via globalThis.crypto.subtle.
 */

export const PROTOCOL_VERSION = 0x01;
export const DATA_CHANNEL_LABEL = 'downdone-p2p-v1';

export const MODE_INITIAL = 0x01;
export const MODE_RESUME = 0x02;

export const DIR_SENDER_TO_RECEIVER = 0x01;
export const DIR_RECEIVER_TO_SENDER = 0x02;

export const MSG_HELLO_SENDER = 0x01;
export const MSG_HELLO_RECEIVER = 0x02;
export const MSG_AUTH_SENDER = 0x03;
export const MSG_AUTH_RECEIVER = 0x04;
export const MSG_ENCRYPTED_FRAME = 0x10;

export const INNER_MANIFEST = 0x20;
export const INNER_REQUEST_RANGE = 0x21;
export const INNER_RANGE_ACK = 0x22;
export const INNER_CHUNK = 0x23;
export const INNER_CREDIT_UPDATE = 0x24;
export const INNER_FILE_COMPLETE = 0x25;
export const INNER_TRANSFER_COMPLETE_ACK = 0x26;
export const INNER_ERROR_ABORT = 0x27;
export const INNER_SELECT_FILES = 0x28;
export const INNER_REQUEST_THUMBNAIL = 0x29;
export const INNER_SELECT_ACK = 0x2a;
export const INNER_THUMBNAIL_DATA = 0x2b;

export const MAX_THUMBNAIL_BYTES = 48 * 1024;
const ALLOWED_THUMBNAIL_MIMES = new Set(['image/jpeg', 'image/png', 'image/webp']);

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder('utf-8', { fatal: true });

const TRANSCRIPT_DOMAIN = textEncoder.encode('DownDone-P2P-v1-Transcript');
const SIGNAL_RESUME_DOMAIN = textEncoder.encode('downdone-p2p-v1-signal-resume');
const SIGNAL_INITIAL_DOMAIN = textEncoder.encode('downdone-p2p-v1-signal-initial');
const INFO_INITIAL_AUTH = textEncoder.encode('downdone-p2p-v1-auth');
const INFO_INITIAL_PSK = textEncoder.encode('downdone-p2p-v1-psk');
const INFO_RESUME_AUTH = textEncoder.encode('downdone-p2p-v1-resume-auth');
const INFO_RESUME_PSK = textEncoder.encode('downdone-p2p-v1-resume-psk');
const INFO_AEAD = textEncoder.encode('downdone-p2p-v1-aead');
const LABEL_SENDER = textEncoder.encode('sender');
const LABEL_RECEIVER = textEncoder.encode('receiver');

const B64URL_ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
const B64URL_LOOKUP = new Int16Array(128).fill(-1);
for (let i = 0; i < B64URL_ALPHABET.length; i += 1) {
  B64URL_LOOKUP[B64URL_ALPHABET.charCodeAt(i)] = i;
}

const HEX_CHARS = '0123456789abcdef';
const HEX_64_RE = /^[0-9a-fA-F]{64}$/;
const FINGERPRINT_VALUE_RE = /^sha-256 ([0-9a-f]{2}(?::[0-9a-f]{2}){31})$/i;

function getSubtle() {
  const subtle = globalThis.crypto?.subtle;
  if (!subtle) {
    throw new Error('WebCrypto subtle API is unavailable (requires HTTPS or secure context)');
  }
  return subtle;
}

export function randomBytes(length) {
  const out = new Uint8Array(length);
  globalThis.crypto.getRandomValues(out);
  return out;
}

export function utf8Encode(str) {
  return textEncoder.encode(str);
}

export function utf8Decode(bytes) {
  return textDecoder.decode(bytes);
}

export function concatBytes(...arrays) {
  let total = 0;
  for (const a of arrays) {
    total += a.byteLength;
  }
  const out = new Uint8Array(total);
  let offset = 0;
  for (const a of arrays) {
    out.set(a, offset);
    offset += a.byteLength;
  }
  return out;
}

export function zeroize(...buffers) {
  for (const buf of buffers) {
    if (!buf) continue;
    if (buf instanceof Uint8Array) {
      buf.fill(0);
    } else if (ArrayBuffer.isView(buf)) {
      new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength).fill(0);
    } else if (buf instanceof ArrayBuffer) {
      new Uint8Array(buf).fill(0);
    }
  }
}

export function bytesToHex(bytes) {
  let out = '';
  for (let i = 0; i < bytes.byteLength; i += 1) {
    const b = bytes[i];
    out += HEX_CHARS[b >>> 4] + HEX_CHARS[b & 0x0f];
  }
  return out;
}

export function hexToBytes(hex) {
  if (typeof hex !== 'string' || hex.length === 0 || (hex.length & 1) !== 0 || !/^[0-9a-fA-F]+$/.test(hex)) {
    throw new Error('Invalid hex string');
  }
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i += 1) {
    out[i] = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

export function base64UrlEncode(bytes) {
  let out = '';
  const len = bytes.byteLength;
  let i = 0;
  for (; i + 2 < len; i += 3) {
    const n = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
    out +=
      B64URL_ALPHABET[(n >>> 18) & 63] +
      B64URL_ALPHABET[(n >>> 12) & 63] +
      B64URL_ALPHABET[(n >>> 6) & 63] +
      B64URL_ALPHABET[n & 63];
  }
  const rem = len - i;
  if (rem === 1) {
    const n = bytes[i] << 16;
    out += B64URL_ALPHABET[(n >>> 18) & 63] + B64URL_ALPHABET[(n >>> 12) & 63];
  } else if (rem === 2) {
    const n = (bytes[i] << 16) | (bytes[i + 1] << 8);
    out +=
      B64URL_ALPHABET[(n >>> 18) & 63] +
      B64URL_ALPHABET[(n >>> 12) & 63] +
      B64URL_ALPHABET[(n >>> 6) & 63];
  }
  return out;
}

export function base64UrlDecode(str) {
  if (typeof str !== 'string' || str.length === 0) {
    throw new Error('Invalid base64url string');
  }
  const mod = str.length & 3;
  if (mod === 1) {
    throw new Error('Invalid base64url length');
  }
  const outLen = Math.floor((str.length * 3) / 4);
  const out = new Uint8Array(outLen);
  let outIdx = 0;

  let i = 0;
  for (; i + 3 < str.length; i += 4) {
    const c0 = str.charCodeAt(i);
    const c1 = str.charCodeAt(i + 1);
    const c2 = str.charCodeAt(i + 2);
    const c3 = str.charCodeAt(i + 3);
    if (c0 >= 128 || c1 >= 128 || c2 >= 128 || c3 >= 128) {
      throw new Error('Invalid base64url character');
    }
    const v0 = B64URL_LOOKUP[c0];
    const v1 = B64URL_LOOKUP[c1];
    const v2 = B64URL_LOOKUP[c2];
    const v3 = B64URL_LOOKUP[c3];
    if (v0 < 0 || v1 < 0 || v2 < 0 || v3 < 0) {
      throw new Error('Invalid base64url character');
    }
    const n = (v0 << 18) | (v1 << 12) | (v2 << 6) | v3;
    out[outIdx++] = (n >>> 16) & 0xff;
    out[outIdx++] = (n >>> 8) & 0xff;
    out[outIdx++] = n & 0xff;
  }

  if (mod === 2) {
    const c0 = str.charCodeAt(i);
    const c1 = str.charCodeAt(i + 1);
    if (c0 >= 128 || c1 >= 128) throw new Error('Invalid base64url character');
    const v0 = B64URL_LOOKUP[c0];
    const v1 = B64URL_LOOKUP[c1];
    if (v0 < 0 || v1 < 0 || (v1 & 0x0f) !== 0) {
      throw new Error('Invalid base64url tail');
    }
    out[outIdx++] = (v0 << 2) | (v1 >>> 4);
  } else if (mod === 3) {
    const c0 = str.charCodeAt(i);
    const c1 = str.charCodeAt(i + 1);
    const c2 = str.charCodeAt(i + 2);
    if (c0 >= 128 || c1 >= 128 || c2 >= 128) throw new Error('Invalid base64url character');
    const v0 = B64URL_LOOKUP[c0];
    const v1 = B64URL_LOOKUP[c1];
    const v2 = B64URL_LOOKUP[c2];
    if (v0 < 0 || v1 < 0 || v2 < 0 || (v2 & 0x03) !== 0) {
      throw new Error('Invalid base64url tail');
    }
    out[outIdx++] = (v0 << 2) | (v1 >>> 4);
    out[outIdx++] = ((v1 & 0x0f) << 4) | (v2 >>> 2);
  }

  return out;
}

/**
 * Parse and validate /s/<sessionId>#<secret> link parameters.
 */
export function parseShareLink(pathname, hash) {
  const match = /^\/s\/([A-Za-z0-9_-]+)$/.exec(pathname || '');
  if (!match) {
    throw new Error('INVALID_LINK_PATH');
  }
  const sessionId = match[1];
  let sessionIdBytes;
  try {
    sessionIdBytes = base64UrlDecode(sessionId);
  } catch {
    throw new Error('INVALID_SESSION_ID');
  }
  if (sessionIdBytes.byteLength !== 16) {
    throw new Error('INVALID_SESSION_ID');
  }

  const rawHash = typeof hash === 'string' && hash.startsWith('#') ? hash.slice(1) : hash || '';
  if (!rawHash) {
    throw new Error('MISSING_SECRET');
  }
  let secretBytes;
  try {
    secretBytes = base64UrlDecode(rawHash);
  } catch {
    throw new Error('INVALID_SECRET');
  }
  if (secretBytes.byteLength !== 32) {
    zeroize(secretBytes);
    throw new Error('INVALID_SECRET');
  }

  return {
    sessionId,
    sessionIdBytes,
    secretStr: rawHash,
    secretBytes,
  };
}

/**
 * Strict DTLS fingerprint parser.
 * Requires EXACTLY ONE unique `a=fingerprint:sha-256 <95-char colon-hex>` across the entire SDP
 * (case-normalized lowercase: "sha-256 xx:xx:...:xx").
 * Rejects 0 fingerprints, multiple distinct fingerprints, non-sha-256 algorithms, or malformed lines.
 */
export function extractDtlsFingerprint(sdp) {
  if (typeof sdp !== 'string' || sdp.length === 0) {
    throw new Error('SDP is empty');
  }

  const lines = sdp.split(/\r?\n/);
  const uniqueFingerprints = new Set();

  for (const rawLine of lines) {
    if (!/^a=fingerprint:/i.test(rawLine)) {
      continue;
    }
    if (!rawLine.startsWith('a=fingerprint:')) {
      throw new Error('Malformed SDP fingerprint attribute prefix');
    }
    const value = rawLine.slice('a=fingerprint:'.length);
    const match = FINGERPRINT_VALUE_RE.exec(value);
    if (!match) {
      throw new Error('Non-sha-256 or malformed DTLS fingerprint in SDP');
    }
    uniqueFingerprints.add(`sha-256 ${match[1].toLowerCase()}`);
  }

  if (uniqueFingerprints.size !== 1) {
    throw new Error(`Expected exactly 1 unique DTLS sha-256 fingerprint, found ${uniqueFingerprints.size}`);
  }

  return uniqueFingerprints.values().next().value;
}

/**
 * Derive signaling resumeAuthKey = SHA-256(UTF8("downdone-p2p-v1-signal-resume") || raw32(resumeToken)).
 */
export async function deriveResumeAuthKey(resumeTokenBytes) {
  return deriveSignalingAuthKey(SIGNAL_RESUME_DOMAIN, resumeTokenBytes);
}

async function deriveSignalingAuthKey(domain, secretBytes) {
  if (!(secretBytes instanceof Uint8Array) || secretBytes.byteLength !== 32) {
    throw new Error('Signaling secret must be 32 bytes');
  }
  const subtle = getSubtle();
  const input = concatBytes(domain, secretBytes);
  try {
    const hash = await subtle.digest('SHA-256', input);
    return new Uint8Array(hash);
  } finally {
    zeroize(input);
  }
}

/**
 * Compute signaling resume proof = hex(HMAC-SHA256(raw32(resumeAuthKey), UTF8(nonce))).
 */
export async function computeSignalingResumeProof(resumeTokenBytes, nonce) {
  return computeSignalingProof(SIGNAL_RESUME_DOMAIN, resumeTokenBytes, nonce);
}

export async function computeSignalingInitialProof(secretBytes, nonce) {
  return computeSignalingProof(SIGNAL_INITIAL_DOMAIN, secretBytes, nonce);
}

async function computeSignalingProof(domain, secretBytes, nonce) {
  if (typeof nonce !== 'string' || nonce.length === 0) {
    throw new Error('nonce must be a non-empty string');
  }
  const subtle = getSubtle();
  const authKey = await deriveSignalingAuthKey(domain, secretBytes);
  try {
    const hmacKey = await subtle.importKey(
      'raw',
      authKey,
      { name: 'HMAC', hash: 'SHA-256' },
      false,
      ['sign'],
    );
    const sig = await subtle.sign('HMAC', hmacKey, utf8Encode(nonce));
    return bytesToHex(new Uint8Array(sig));
  } finally {
    zeroize(authKey);
  }
}

/**
 * Generate ephemeral ECDH P-256 key pair (private key non-extractable).
 */
export async function generateEphemeralKeyPair() {
  const subtle = getSubtle();
  const keyPair = await subtle.generateKey(
    { name: 'ECDH', namedCurve: 'P-256' },
    false,
    ['deriveBits'],
  );
  const rawPub = new Uint8Array(await subtle.exportKey('raw', keyPair.publicKey));
  if (rawPub.byteLength !== 65 || rawPub[0] !== 0x04) {
    throw new Error('Unexpected ephemeral P-256 public key format');
  }
  return {
    privateKey: keyPair.privateKey,
    publicKey: keyPair.publicKey,
    publicKeyBytes: rawPub,
  };
}

/**
 * Encode HELLO_SENDER (0x01) or HELLO_RECEIVER (0x02): 100 bytes.
 */
export function encodeHello({ type, mode, publicKeyBytes, nonce }) {
  if (type !== MSG_HELLO_SENDER && type !== MSG_HELLO_RECEIVER) {
    throw new Error('Invalid HELLO message type');
  }
  if (mode !== MODE_INITIAL && mode !== MODE_RESUME) {
    throw new Error('Invalid HELLO mode');
  }
  if (!(publicKeyBytes instanceof Uint8Array) || publicKeyBytes.byteLength !== 65 || publicKeyBytes[0] !== 0x04) {
    throw new Error('publicKeyBytes must be 65-byte uncompressed P-256 point');
  }
  if (!(nonce instanceof Uint8Array) || nonce.byteLength !== 32) {
    throw new Error('nonce must be 32 bytes');
  }

  const out = new Uint8Array(100);
  out[0] = type;
  out[1] = PROTOCOL_VERSION;
  out[2] = mode;
  out.set(publicKeyBytes, 3);
  out.set(nonce, 68);
  return out;
}

/**
 * Decode and validate a 100-byte HELLO message.
 */
export function decodeHello(bytes, expectedType) {
  const buf = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  if (buf.byteLength !== 100) {
    throw new Error(`Invalid HELLO length: ${buf.byteLength}`);
  }
  const type = buf[0];
  if (expectedType !== undefined && type !== expectedType) {
    throw new Error(`Unexpected HELLO type: 0x${type.toString(16)}`);
  }
  if (type !== MSG_HELLO_SENDER && type !== MSG_HELLO_RECEIVER) {
    throw new Error(`Unknown HELLO type: 0x${type.toString(16)}`);
  }
  const version = buf[1];
  if (version !== PROTOCOL_VERSION) {
    throw new Error(`Unsupported protocol version: ${version}`);
  }
  const mode = buf[2];
  if (mode !== MODE_INITIAL && mode !== MODE_RESUME) {
    throw new Error(`Unsupported handshake mode: ${mode}`);
  }
  const publicKeyBytes = buf.slice(3, 68);
  if (publicKeyBytes[0] !== 0x04) {
    throw new Error('Peer ephemeral public key is not an uncompressed P-256 point');
  }
  const nonce = buf.slice(68, 100);
  return { type, version, mode, publicKeyBytes, nonce };
}

/**
 * Compute transcriptHash:
 * SHA-256(UTF8("DownDone-P2P-v1-Transcript") || ver(1B) || sessionIdBytes(16B) || mode(1B)
 *   || u16BE(fpS.len) || fpS || u16BE(fpR.len) || fpR || pubS(65B) || pubR(65B) || nonceS(32B) || nonceR(32B))
 */
export async function computeTranscriptHash({
  version = PROTOCOL_VERSION,
  sessionIdBytes,
  mode,
  fpSender,
  fpReceiver,
  pubSender,
  pubReceiver,
  nonceSender,
  nonceReceiver,
}) {
  if (!(sessionIdBytes instanceof Uint8Array) || sessionIdBytes.byteLength !== 16) {
    throw new Error('sessionIdBytes must be 16 bytes');
  }
  if (mode !== MODE_INITIAL && mode !== MODE_RESUME) {
    throw new Error('Invalid mode');
  }
  if (typeof fpSender !== 'string' || typeof fpReceiver !== 'string') {
    throw new Error('DTLS fingerprints must be strings');
  }
  if (!(pubSender instanceof Uint8Array) || pubSender.byteLength !== 65) {
    throw new Error('pubSender must be 65 bytes');
  }
  if (!(pubReceiver instanceof Uint8Array) || pubReceiver.byteLength !== 65) {
    throw new Error('pubReceiver must be 65 bytes');
  }
  if (!(nonceSender instanceof Uint8Array) || nonceSender.byteLength !== 32) {
    throw new Error('nonceSender must be 32 bytes');
  }
  if (!(nonceReceiver instanceof Uint8Array) || nonceReceiver.byteLength !== 32) {
    throw new Error('nonceReceiver must be 32 bytes');
  }

  const fpSBytes = utf8Encode(fpSender);
  const fpRBytes = utf8Encode(fpReceiver);
  if (fpSBytes.byteLength > 0xffff || fpRBytes.byteLength > 0xffff) {
    throw new Error('Fingerprint exceeds u16 length');
  }

  const fpSLen = new Uint8Array(2);
  new DataView(fpSLen.buffer).setUint16(0, fpSBytes.byteLength, false);
  const fpRLen = new Uint8Array(2);
  new DataView(fpRLen.buffer).setUint16(0, fpRBytes.byteLength, false);

  const preimage = concatBytes(
    TRANSCRIPT_DOMAIN,
    new Uint8Array([version]),
    sessionIdBytes,
    new Uint8Array([mode]),
    fpSLen,
    fpSBytes,
    fpRLen,
    fpRBytes,
    pubSender,
    pubReceiver,
    nonceSender,
    nonceReceiver,
  );

  const subtle = getSubtle();
  const digest = await subtle.digest('SHA-256', preimage);
  return new Uint8Array(digest);
}

/**
 * Derive authKey (HMAC-SHA256 CryptoKey) and sessionKey (AES-256-GCM CryptoKey, extractable: false).
 * Zeroizes all intermediate raw key TypedArrays before returning.
 */
export async function deriveHandshakeKeys({
  mode,
  sessionIdBytes,
  secretBytes,
  resumeTokenBytes = null,
  localPrivateKey,
  remotePublicKeyBytes,
  transcriptHash,
}) {
  if (!(sessionIdBytes instanceof Uint8Array) || sessionIdBytes.byteLength !== 16) {
    throw new Error('sessionIdBytes must be 16 bytes');
  }
  if (!(secretBytes instanceof Uint8Array) || secretBytes.byteLength !== 32) {
    throw new Error('secretBytes must be 32 bytes');
  }
  if (!(remotePublicKeyBytes instanceof Uint8Array) || remotePublicKeyBytes.byteLength !== 65 || remotePublicKeyBytes[0] !== 0x04) {
    throw new Error('remotePublicKeyBytes must be 65-byte uncompressed P-256 point');
  }
  if (!(transcriptHash instanceof Uint8Array) || transcriptHash.byteLength !== 32) {
    throw new Error('transcriptHash must be 32 bytes');
  }

  let ikmBase;
  let authInfo;
  let pskInfo;

  if (mode === MODE_INITIAL) {
    ikmBase = secretBytes.slice();
    authInfo = INFO_INITIAL_AUTH;
    pskInfo = INFO_INITIAL_PSK;
  } else if (mode === MODE_RESUME) {
    if (!(resumeTokenBytes instanceof Uint8Array) || resumeTokenBytes.byteLength !== 32) {
      throw new Error('resumeTokenBytes (32 bytes) required for resume mode');
    }
    ikmBase = concatBytes(secretBytes, resumeTokenBytes);
    authInfo = INFO_RESUME_AUTH;
    pskInfo = INFO_RESUME_PSK;
  } else {
    throw new Error(`Unsupported mode: ${mode}`);
  }

  const subtle = getSubtle();
  let authKeyRaw = null;
  let pskKeyRaw = null;
  let ecdhRaw = null;
  let sessionKeyIkm = null;

  try {
    const baseHkdfKey = await subtle.importKey('raw', ikmBase, 'HKDF', false, ['deriveBits']);

    authKeyRaw = new Uint8Array(
      await subtle.deriveBits(
        { name: 'HKDF', hash: 'SHA-256', salt: sessionIdBytes, info: authInfo },
        baseHkdfKey,
        256,
      ),
    );
    const authKey = await subtle.importKey(
      'raw',
      authKeyRaw,
      { name: 'HMAC', hash: 'SHA-256' },
      false,
      ['sign', 'verify'],
    );

    pskKeyRaw = new Uint8Array(
      await subtle.deriveBits(
        { name: 'HKDF', hash: 'SHA-256', salt: sessionIdBytes, info: pskInfo },
        baseHkdfKey,
        256,
      ),
    );

    const remotePubKey = await subtle.importKey(
      'raw',
      remotePublicKeyBytes,
      { name: 'ECDH', namedCurve: 'P-256' },
      false,
      [],
    );
    ecdhRaw = new Uint8Array(
      await subtle.deriveBits(
        { name: 'ECDH', public: remotePubKey },
        localPrivateKey,
        256,
      ),
    );

    sessionKeyIkm = concatBytes(ecdhRaw, pskKeyRaw);
    const sessionHkdfKey = await subtle.importKey('raw', sessionKeyIkm, 'HKDF', false, ['deriveKey']);
    const sessionKey = await subtle.deriveKey(
      { name: 'HKDF', hash: 'SHA-256', salt: transcriptHash, info: INFO_AEAD },
      sessionHkdfKey,
      { name: 'AES-GCM', length: 256 },
      false,
      ['encrypt', 'decrypt'],
    );

    return { authKey, sessionKey };
  } finally {
    zeroize(ikmBase, authKeyRaw, pskKeyRaw, ecdhRaw, sessionKeyIkm);
  }
}

/**
 * Build AUTH_SENDER (0x03) or AUTH_RECEIVER (0x04): 33 bytes.
 */
export async function computeAuthMessage(authKey, transcriptHash, role) {
  const subtle = getSubtle();
  const isSender = role === 'sender';
  if (!isSender && role !== 'receiver') {
    throw new Error('role must be sender or receiver');
  }
  const data = concatBytes(transcriptHash, isSender ? LABEL_SENDER : LABEL_RECEIVER);
  const mac = new Uint8Array(await subtle.sign('HMAC', authKey, data));
  const out = new Uint8Array(33);
  out[0] = isSender ? MSG_AUTH_SENDER : MSG_AUTH_RECEIVER;
  out.set(mac, 1);
  return out;
}

/**
 * Constant-time verification of AUTH_SENDER (0x03) or AUTH_RECEIVER (0x04) via crypto.subtle.verify.
 */
export async function verifyAuthMessage(authKey, transcriptHash, expectedRole, msgBytes) {
  const buf = msgBytes instanceof Uint8Array ? msgBytes : new Uint8Array(msgBytes);
  const isSender = expectedRole === 'sender';
  if (!isSender && expectedRole !== 'receiver') {
    throw new Error('expectedRole must be sender or receiver');
  }
  const expectedType = isSender ? MSG_AUTH_SENDER : MSG_AUTH_RECEIVER;
  if (buf.byteLength !== 33 || buf[0] !== expectedType) {
    return false;
  }
  const subtle = getSubtle();
  const data = concatBytes(transcriptHash, isSender ? LABEL_SENDER : LABEL_RECEIVER);
  return subtle.verify('HMAC', authKey, buf.subarray(1, 33), data);
}

/**
 * Strict AEAD frame encoder/decoder with monotonic 64-bit sequence numbers and epoch binding.
 * Header (13B): [0x10][dir(1B)][epoch(3B BE)][seq(8B BE)]
 * Nonce  (12B): header[1..13]
 * AAD    (29B): header[0..13] || sessionIdBytes(16B)
 */
export class SessionCipher {
  constructor({ sessionKey, sessionIdBytes, localRole, epoch = 0 }) {
    if (!(sessionIdBytes instanceof Uint8Array) || sessionIdBytes.byteLength !== 16) {
      throw new Error('sessionIdBytes must be 16 bytes');
    }
    if (localRole !== 'sender' && localRole !== 'receiver') {
      throw new Error('localRole must be sender or receiver');
    }
    if (!Number.isInteger(epoch) || epoch < 0 || epoch > 0xffffff) {
      throw new Error('epoch must be a 24-bit unsigned integer');
    }
    this._key = sessionKey;
    this._sessionIdBytes = sessionIdBytes.slice();
    this._epoch = epoch;
    this._sendDir = localRole === 'sender' ? DIR_SENDER_TO_RECEIVER : DIR_RECEIVER_TO_SENDER;
    this._recvDir = localRole === 'sender' ? DIR_RECEIVER_TO_SENDER : DIR_SENDER_TO_RECEIVER;
    this._sendSeq = 0n;
    this._recvSeq = 0n;
    this._encryptChain = Promise.resolve();
    this._decryptChain = Promise.resolve();
  }

  get sendSeq() {
    return this._sendSeq;
  }

  get recvSeq() {
    return this._recvSeq;
  }

  get epoch() {
    return this._epoch;
  }

  encrypt(plaintext) {
    const pt = plaintext instanceof Uint8Array ? plaintext.slice() : new Uint8Array(plaintext).slice();

    const run = this._encryptChain.then(async () => {
      if (this._sendSeq >= 0xffffffffffffffffn) {
        throw new Error('Sequence number exhausted');
      }

      // Strictly allocate and advance sendSeq before awaiting WebCrypto (prevents nonce reuse)
      const seq = this._sendSeq;
      this._sendSeq = seq + 1n;

      const header = new Uint8Array(13);
      header[0] = MSG_ENCRYPTED_FRAME;
      header[1] = this._sendDir;
      header[2] = (this._epoch >>> 16) & 0xff;
      header[3] = (this._epoch >>> 8) & 0xff;
      header[4] = this._epoch & 0xff;
      new DataView(header.buffer).setBigUint64(5, seq, false);

      const nonce = header.subarray(1, 13);
      const aad = new Uint8Array(29);
      aad.set(header, 0);
      aad.set(this._sessionIdBytes, 13);

      const subtle = getSubtle();
      const ct = new Uint8Array(
        await subtle.encrypt(
          { name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128 },
          this._key,
          pt,
        ),
      );

      const frame = new Uint8Array(13 + ct.byteLength);
      frame.set(header, 0);
      frame.set(ct, 13);
      return frame;
    });

    this._encryptChain = run.catch(() => {});
    return run;
  }

  decrypt(frameBytes) {
    const frame = frameBytes instanceof Uint8Array ? frameBytes.slice() : new Uint8Array(frameBytes).slice();

    const run = this._decryptChain.then(async () => {
      if (frame.byteLength < 30) {
        throw new Error('Encrypted frame too short');
      }
      if (frame[0] !== MSG_ENCRYPTED_FRAME) {
        throw new Error(`Unexpected frame type: 0x${frame[0].toString(16)}`);
      }
      if (frame[1] !== this._recvDir) {
        throw new Error(`Unexpected frame direction: 0x${frame[1].toString(16)}`);
      }

      const epoch = (frame[2] << 16) | (frame[3] << 8) | frame[4];
      if (epoch !== this._epoch) {
        throw new Error(`Unexpected frame epoch: ${epoch} (expected ${this._epoch})`);
      }

      const view = new DataView(frame.buffer, frame.byteOffset, frame.byteLength);
      const seq = view.getBigUint64(5, false);
      if (seq !== this._recvSeq) {
        throw new Error(`Out-of-order or replayed sequence number: ${seq} (expected ${this._recvSeq})`);
      }

      const header = frame.subarray(0, 13);
      const nonce = frame.subarray(1, 13);
      const aad = new Uint8Array(29);
      aad.set(header, 0);
      aad.set(this._sessionIdBytes, 13);

      const subtle = getSubtle();
      const ptBuf = await subtle.decrypt(
        { name: 'AES-GCM', iv: nonce, additionalData: aad, tagLength: 128 },
        this._key,
        frame.subarray(13),
      );

      // Increment strictly AFTER successful authenticated decryption
      this._recvSeq += 1n;
      return new Uint8Array(ptBuf);
    });

    this._decryptChain = run.catch(() => {});
    return run;
  }
}

/**
 * Encode a JSON inner message: [typeByte][UTF-8 JSON].
 */
export function encodeJsonInner(typeByte, obj) {
  const body = utf8Encode(JSON.stringify(obj));
  const out = new Uint8Array(1 + body.byteLength);
  out[0] = typeByte;
  out.set(body, 1);
  return out;
}

/**
 * Decode a JSON inner message, verifying its leading type byte.
 */
export function decodeJsonInner(plaintext, expectedType) {
  const pt = plaintext instanceof Uint8Array ? plaintext : new Uint8Array(plaintext);
  if (pt.byteLength < 2) {
    throw new Error('Inner JSON message too short');
  }
  if (expectedType !== undefined && pt[0] !== expectedType) {
    throw new Error(`Unexpected inner message type: 0x${pt[0].toString(16)}`);
  }
  const parsed = JSON.parse(utf8Decode(pt.subarray(1)));
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error('Inner JSON payload must be an object');
  }
  return parsed;
}

/**
 * Encode binary CHUNK (0x23): [0x23][fileId(4B BE)][offset(8B BE)][length(4B BE)][payload].
 */
export function encodeChunkInner(fileId, offset, payload) {
  const data = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
  const out = new Uint8Array(17 + data.byteLength);
  const view = new DataView(out.buffer);
  out[0] = INNER_CHUNK;
  view.setUint32(1, fileId >>> 0, false);
  view.setBigUint64(5, BigInt(offset), false);
  view.setUint32(13, data.byteLength >>> 0, false);
  out.set(data, 17);
  return out;
}

/**
 * Decode and strictly validate binary CHUNK (0x23).
 */
export function decodeChunkInner(plaintext) {
  const pt = plaintext instanceof Uint8Array ? plaintext : new Uint8Array(plaintext);
  if (pt.byteLength < 17 || pt[0] !== INNER_CHUNK) {
    throw new Error('Malformed CHUNK inner message');
  }
  const view = new DataView(pt.buffer, pt.byteOffset, pt.byteLength);
  const fileId = view.getUint32(1, false);
  const offsetBig = view.getBigUint64(5, false);
  if (offsetBig > BigInt(Number.MAX_SAFE_INTEGER)) {
    throw new Error('CHUNK offset exceeds safe integer range');
  }
  const length = view.getUint32(13, false);
  if (pt.byteLength !== 17 + length) {
    throw new Error(`CHUNK length mismatch: header=${length}, actual=${pt.byteLength - 17}`);
  }
  return {
    fileId,
    offset: Number(offsetBig),
    length,
    payload: pt.subarray(17, 17 + length),
  };
}

/**
 * Encode binary THUMBNAIL_DATA (0x2B):
 * [0x2B][fileId(4B BE)][status(1B)][mimeLen(1B)][mimeUTF8][dataLen(4B BE)][imageBytes]
 */
export function encodeThumbnailDataInner({ fileId, ok, mimeType = 'image/jpeg', data = new Uint8Array(0) }) {
  if (!Number.isInteger(fileId) || fileId < 0 || fileId > 0xffffffff) {
    throw new Error('Invalid fileId for THUMBNAIL_DATA');
  }
  const isOk = Boolean(ok);
  let mimeBytes = new Uint8Array(0);
  let payload = new Uint8Array(0);
  if (isOk) {
    if (typeof mimeType !== 'string' || !ALLOWED_THUMBNAIL_MIMES.has(mimeType)) {
      throw new Error(`Unsupported thumbnail mimeType: ${String(mimeType)}`);
    }
    mimeBytes = utf8Encode(mimeType);
    if (mimeBytes.byteLength === 0 || mimeBytes.byteLength > 255) {
      throw new Error('Invalid thumbnail mimeType length');
    }
    payload = data instanceof Uint8Array ? data : new Uint8Array(data);
    if (payload.byteLength === 0 || payload.byteLength > MAX_THUMBNAIL_BYTES) {
      throw new Error(`Thumbnail payload size out of bounds: ${payload.byteLength}`);
    }
  }
  const out = new Uint8Array(11 + mimeBytes.byteLength + payload.byteLength);
  const view = new DataView(out.buffer);
  out[0] = INNER_THUMBNAIL_DATA;
  view.setUint32(1, fileId >>> 0, false);
  out[5] = isOk ? 1 : 0;
  out[6] = mimeBytes.byteLength;
  out.set(mimeBytes, 7);
  view.setUint32(7 + mimeBytes.byteLength, payload.byteLength >>> 0, false);
  out.set(payload, 11 + mimeBytes.byteLength);
  return out;
}

/**
 * Decode and strictly validate binary THUMBNAIL_DATA (0x2B).
 */
export function decodeThumbnailDataInner(plaintext) {
  const pt = plaintext instanceof Uint8Array ? plaintext : new Uint8Array(plaintext);
  if (pt.byteLength < 11 || pt[0] !== INNER_THUMBNAIL_DATA) {
    throw new Error('Malformed THUMBNAIL_DATA inner message');
  }
  const view = new DataView(pt.buffer, pt.byteOffset, pt.byteLength);
  const fileId = view.getUint32(1, false);
  const status = pt[5];
  if (status !== 0 && status !== 1) {
    throw new Error(`Invalid THUMBNAIL_DATA status: ${status}`);
  }
  const mimeLen = pt[6];
  if (pt.byteLength < 11 + mimeLen) {
    throw new Error('Malformed THUMBNAIL_DATA mime length');
  }
  const mimeType = mimeLen > 0 ? utf8Decode(pt.subarray(7, 7 + mimeLen)) : '';
  const dataLen = view.getUint32(7 + mimeLen, false);
  if (pt.byteLength !== 11 + mimeLen + dataLen) {
    throw new Error(`THUMBNAIL_DATA length mismatch: header=${dataLen}, actual=${pt.byteLength - (11 + mimeLen)}`);
  }
  if (status === 0) {
    if (mimeLen !== 0 || dataLen !== 0) {
      throw new Error('Unavailable THUMBNAIL_DATA must have empty mime and payload');
    }
    return {
      fileId,
      ok: false,
      mimeType: '',
      data: new Uint8Array(0),
    };
  }
  if (!ALLOWED_THUMBNAIL_MIMES.has(mimeType)) {
    throw new Error(`Disallowed thumbnail mimeType: ${mimeType}`);
  }
  if (dataLen === 0 || dataLen > MAX_THUMBNAIL_BYTES) {
    throw new Error(`Thumbnail size exceeds limit: ${dataLen}`);
  }
  return {
    fileId,
    ok: true,
    mimeType,
    data: pt.subarray(11 + mimeLen, 11 + mimeLen + dataLen),
  };
}

const DISALLOWED_NAME_CHAR_RE = /[\x00-\x1f\x7f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/;

/**
 * Validate a manifest relative path against traversal, absolute paths, BiDi overrides, and control chars.
 */
export function validateRelPath(relPath) {
  if (typeof relPath !== 'string' || relPath.length === 0 || relPath.length > 1024) {
    throw new Error('Invalid relPath length');
  }
  if (relPath.startsWith('/') || relPath.startsWith('\\') || relPath.includes('\\')) {
    throw new Error('relPath must be relative with forward slashes');
  }
  if (/^[A-Za-z]:/.test(relPath)) {
    throw new Error('relPath must not contain drive prefix');
  }
  if (DISALLOWED_NAME_CHAR_RE.test(relPath)) {
    throw new Error('relPath contains disallowed control or BiDi characters');
  }
  const segments = relPath.split('/');
  for (const seg of segments) {
    const trimmed = seg.trim();
    if (seg.length === 0 || trimmed.length === 0 || trimmed === '.' || trimmed === '..') {
      throw new Error('relPath contains path traversal or empty segment');
    }
  }
  return relPath;
}

/**
 * Strictly validate a MANIFEST (0x20) payload.
 */
export function validateManifest(manifest, mode) {
  if (!manifest || typeof manifest !== 'object' || Array.isArray(manifest)) {
    throw new Error('Manifest must be an object');
  }
  if (manifest.version !== 1) {
    throw new Error(`Unsupported manifest version: ${manifest.version}`);
  }
  if (
    typeof manifest.shareName !== 'string' ||
    manifest.shareName.length === 0 ||
    manifest.shareName.length > 255 ||
    manifest.shareName.includes('/') ||
    manifest.shareName.includes('\\')
  ) {
    throw new Error('Invalid manifest shareName');
  }
  if (DISALLOWED_NAME_CHAR_RE.test(manifest.shareName)) {
    throw new Error('Invalid control or BiDi char in manifest shareName');
  }
  const trimmedShareName = manifest.shareName.trim();
  if (trimmedShareName.length === 0 || trimmedShareName === '.' || trimmedShareName === '..') {
    throw new Error('Invalid manifest shareName');
  }
  if (typeof manifest.isMultiFile !== 'boolean') {
    throw new Error('manifest.isMultiFile must be a boolean');
  }
  if (!Number.isSafeInteger(manifest.totalSize) || manifest.totalSize < 0) {
    throw new Error('Invalid manifest.totalSize');
  }
  if (!Array.isArray(manifest.files) || manifest.files.length === 0 || manifest.files.length > 50_000) {
    throw new Error('manifest.files must be a non-empty array');
  }
  if (!manifest.isMultiFile && manifest.files.length !== 1) {
    throw new Error('Single-file manifest (isMultiFile=false) must contain exactly 1 file');
  }

  const seenIds = new Set();
  const seenPaths = new Set();
  let sumSize = 0;
  const validatedFiles = [];

  for (const f of manifest.files) {
    if (!f || typeof f !== 'object' || Array.isArray(f)) {
      throw new Error('Invalid file entry in manifest');
    }
    if (!Number.isInteger(f.id) || f.id < 0 || f.id > 0xffffffff) {
      throw new Error('Invalid file id in manifest');
    }
    if (seenIds.has(f.id)) {
      throw new Error(`Duplicate file id in manifest: ${f.id}`);
    }
    seenIds.add(f.id);

    const relPath = validateRelPath(f.relPath);
    const normPath = relPath.toLowerCase();
    if (seenPaths.has(normPath)) {
      throw new Error(`Duplicate file relPath in manifest: ${relPath}`);
    }
    seenPaths.add(normPath);

    if (!Number.isSafeInteger(f.size) || f.size < 0) {
      throw new Error(`Invalid file size for ${relPath}`);
    }
    if (f.hasThumb !== undefined && f.hasThumb !== null && typeof f.hasThumb !== 'boolean') {
      throw new Error(`Invalid hasThumb flag for ${relPath}`);
    }
    sumSize += f.size;
    if (!Number.isSafeInteger(sumSize)) {
      throw new Error('Manifest total size overflow');
    }

    validatedFiles.push({
      id: f.id,
      relPath,
      size: f.size,
      hasThumb: f.hasThumb === true,
    });
  }

  if (sumSize !== manifest.totalSize) {
    throw new Error(`Manifest totalSize mismatch: declared=${manifest.totalSize}, sum=${sumSize}`);
  }

  if (
    manifest.supportsSelection !== undefined &&
    manifest.supportsSelection !== null &&
    typeof manifest.supportsSelection !== 'boolean'
  ) {
    throw new Error('Invalid manifest.supportsSelection');
  }
  if (
    manifest.supportsThumbnails !== undefined &&
    manifest.supportsThumbnails !== null &&
    typeof manifest.supportsThumbnails !== 'boolean'
  ) {
    throw new Error('Invalid manifest.supportsThumbnails');
  }

  let resumeTokenBytes = null;
  if (manifest.resumeToken !== undefined && manifest.resumeToken !== null) {
    if (mode !== MODE_INITIAL) {
      throw new Error('resumeToken is only allowed in initial mode');
    }
    if (typeof manifest.resumeToken !== 'string' || !HEX_64_RE.test(manifest.resumeToken)) {
      throw new Error('Invalid manifest.resumeToken format');
    }
    resumeTokenBytes = hexToBytes(manifest.resumeToken);
  }

  return {
    version: 1,
    shareName: manifest.shareName,
    totalSize: manifest.totalSize,
    isMultiFile: manifest.isMultiFile,
    files: validatedFiles,
    supportsSelection: manifest.supportsSelection === true,
    supportsThumbnails: manifest.supportsThumbnails === true,
    resumeTokenBytes,
  };
}
