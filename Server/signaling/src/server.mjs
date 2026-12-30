import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { RateLimiter, extractClientIp } from './rate-limiter.mjs';
import { SessionStore, MAX_CUSTOM_DURATION_HOURS } from './session-store.mjs';
import { SpaceStore } from './space-store.mjs';
import { WebSocketServer, DEFAULT_MAX_MESSAGE_BYTES } from './ws-server.mjs';

const ROBOTS_TXT = Buffer.from('User-agent: *\nDisallow: /\n', 'utf8');

const MODULE_DIR = path.dirname(fileURLToPath(import.meta.url));
const PUBLIC_DIR = path.resolve(MODULE_DIR, '..', 'public');

const ALLOWED_ASSETS = new Map([
  ['share.css', 'text/css; charset=utf-8'],
  ['landing.css', 'text/css; charset=utf-8'],
  ['site-theme.css', 'text/css; charset=utf-8'],
  ['site-theme.js', 'application/javascript; charset=utf-8'],
  ['site-share.js', 'application/javascript; charset=utf-8'],
  ['site-download.js', 'application/javascript; charset=utf-8'],
  ['site-navigation.js', 'application/javascript; charset=utf-8'],
  ['site-language.js', 'application/javascript; charset=utf-8'],
  ['site-locales.json', 'application/json; charset=utf-8'],
  ['site-icons.svg', 'image/svg+xml'],
  ['kofi-cup.png', 'image/png'],
  ['legal.css', 'text/css; charset=utf-8'],
  ['provider-google-drive.png', 'image/png'],
  ['provider-dropbox.png', 'image/png'],
  ['provider-yandex-disk.png', 'image/png'],
  ['provider-cloud.svg', 'image/svg+xml'],
  ['gate.css', 'text/css; charset=utf-8'],
  ['gate.js', 'application/javascript; charset=utf-8'],
  ['share-app.js', 'application/javascript; charset=utf-8'],
  ['share-crypto.js', 'application/javascript; charset=utf-8'],
  ['space-join.js', 'application/javascript; charset=utf-8'],
  ['space-catalog.js', 'application/javascript; charset=utf-8'],
  ['space-cursor.js', 'application/javascript; charset=utf-8'],
  ['space-drag.js', 'application/javascript; charset=utf-8'],
  ['space-direct.js', 'application/javascript; charset=utf-8'],
  ['space-canvas-commands.js', 'application/javascript; charset=utf-8'],
  ['space-transfer.js', 'application/javascript; charset=utf-8'],
  ['space-file-status.js', 'application/javascript; charset=utf-8'],
  ['space-app.js', 'application/javascript; charset=utf-8'],
  ['space.css', 'text/css; charset=utf-8'],
  ['sha256-stream.js', 'application/javascript; charset=utf-8'],
  ['zip-stream.js', 'application/javascript; charset=utf-8'],
  ['opfs-worker.js', 'application/javascript; charset=utf-8'],
  ['logo.png', 'image/png'],
  ['favicon.png', 'image/png'],
]);

const STUN_URL_RE = /^stun:(?:[A-Za-z0-9.-]+|\[[0-9a-fA-F:]+\])(?::(\d{1,5}))?$/i;

function validateStunUrl(rawUrl) {
  if (typeof rawUrl !== 'string') {
    throw new Error('ICE server URL must be a string');
  }
  const trimmed = rawUrl.trim();
  const match = STUN_URL_RE.exec(trimmed);
  if (!match) {
    throw new Error(`Invalid ICE server URL "${trimmed}": only stun: URLs are allowed (TURN is forbidden)`);
  }
  if (match[1] !== undefined) {
    const port = Number.parseInt(match[1], 10);
    if (!Number.isInteger(port) || port < 1 || port > 65535) {
      throw new Error(`Invalid STUN port in "${trimmed}"`);
    }
  }
  return trimmed;
}

/**
 * Parse and strictly validate STUN-only ICE server configuration.
 * Rejects turn:, turns:, credentials, or malformed URLs.
 */
export function parseIceServers(input) {
  if (input === undefined || input === null || input === '') {
    return [];
  }

  if (typeof input === 'string') {
    const parts = input
      .split(',')
      .map((s) => s.trim())
      .filter((s) => s.length > 0);
    return parts.map((url) => ({ urls: validateStunUrl(url) }));
  }

  if (!Array.isArray(input)) {
    throw new Error('iceServers must be an array or comma-separated STUN URL string');
  }

  const normalized = [];
  for (const entry of input) {
    if (typeof entry === 'string') {
      normalized.push({ urls: validateStunUrl(entry) });
      continue;
    }
    if (!entry || typeof entry !== 'object' || Array.isArray(entry)) {
      throw new Error('Each iceServers entry must be a string or object with urls');
    }
    if (entry.username !== undefined || entry.credential !== undefined) {
      throw new Error('ICE server credentials are forbidden (STUN-only policy)');
    }
    if (typeof entry.urls === 'string') {
      normalized.push({ urls: validateStunUrl(entry.urls) });
    } else if (Array.isArray(entry.urls) && entry.urls.length > 0) {
      normalized.push({ urls: entry.urls.map((u) => validateStunUrl(u)) });
    } else {
      throw new Error('ICE server entry requires a non-empty urls string or array');
    }
  }
  return normalized;
}

function loadStaticAssets(publicDir) {
  const indexHtml = fs.readFileSync(path.join(publicDir, 'index.html'));
  const shareHtml = fs.readFileSync(path.join(publicDir, 'share.html'));
  const spaceHtml = fs.readFileSync(path.join(publicDir, 'space.html'));
  const gateHtml = fs.readFileSync(path.join(publicDir, 'gate.html'));
  const legalPages = new Map(['privacy', 'trademarks', 'branding'].map((name) => [
    `/${name}`, fs.readFileSync(path.join(publicDir, `${name}.html`)),
  ]));
  const assets = new Map();
  const assetsDir = path.join(publicDir, 'assets');
  for (const [name, contentType] of ALLOWED_ASSETS.entries()) {
    const body = fs.readFileSync(path.join(assetsDir, name));
    assets.set(name, { body, contentType });
  }
  return { indexHtml, shareHtml, spaceHtml, gateHtml, legalPages, assets };
}

const REDACTED_LOG_KEYS = new Set([
  'sendertoken',
  'sendertokenhash',
  'hosttoken',
  'hosttokenhash',
  'token',
  'resumeauthkey',
  'proof',
  'nonce',
  'sdp',
  'candidate',
  'authorization',
  'secret',
  'invitesecret',
  'inviteid',
  'spaceid',
  'publickeyb64',
  'password',
  'pin',
  'gatepin',
  'gatepinsha256',
  'gatecookiesecret',
  'cookie',
  'set-cookie',
  'sessionid',
]);

const MAX_HTTP_BODY_BYTES = 1024;
const MAX_GATE_BODY_BYTES = 256;
const GATE_COOKIE_NAME = '__Host-dd_gate';
const GATE_COOKIE_MAX_AGE_SEC = 2_592_000; // 30 days
const HEX_64_RE = /^[0-9a-f]{64}$/i;
const MAX_SDP_LEN = 12_288;
const MAX_ICE_CANDIDATE_LEN = 2048;
const MAX_SDP_MID_LEN = 64;
const MAX_BYE_REASON_LEN = 128;

const DEFAULT_WS_MESSAGE_RATE_LIMIT = Object.freeze({ windowMs: 10_000, max: 120 });

const RELAY_TYPES = new Set(['OFFER', 'ANSWER', 'ICE_CANDIDATE', 'BYE']);
const SPACE_RELAY_TYPES = new Set(['SPACE_OFFER', 'SPACE_ANSWER', 'SPACE_ICE_CANDIDATE', 'SPACE_BYE']);
const CAPABILITIES_HEADER = 'p2p-v1,spaces-v1,spaces-lifecycle-v1';

function buildShareCsp(connectSrc) {
  return `default-src 'none'; script-src 'self'; worker-src 'self'; style-src 'self'; font-src 'self'; connect-src ${connectSrc}; img-src 'self' data:; base-uri 'none'; frame-ancestors 'none'`;
}

function parseHex256(value, label) {
  if (typeof value !== 'string' || !HEX_64_RE.test(value.trim())) {
    throw new Error(`${label} must be a 64-character hex string`);
  }
  return Buffer.from(value.trim().toLowerCase(), 'hex');
}

function extractCookieValue(cookieHeader, cookieName) {
  if (typeof cookieHeader !== 'string' || cookieHeader.length === 0) {
    return null;
  }
  const parts = cookieHeader.split(';');
  for (const part of parts) {
    const eqIdx = part.indexOf('=');
    if (eqIdx === -1) continue;
    const name = part.slice(0, eqIdx).trim();
    if (name === cookieName) {
      return part.slice(eqIdx + 1).trim();
    }
  }
  return null;
}

function signGateToken(expUnixSec, secretBuf) {
  const expStr = String(expUnixSec);
  const hmacHex = crypto.createHmac('sha256', secretBuf).update(`dd-gate-v1:${expStr}`).digest('hex');
  return `${expStr}.${hmacHex}`;
}

function verifyGateToken(token, secretBuf, nowMs) {
  if (typeof token !== 'string' || token.length === 0 || token.length > 128) {
    return false;
  }
  const dotIdx = token.indexOf('.');
  if (dotIdx <= 0 || token.indexOf('.', dotIdx + 1) !== -1) {
    return false;
  }
  const expStr = token.slice(0, dotIdx);
  const sigHex = token.slice(dotIdx + 1);
  if (!/^\d{1,12}$/.test(expStr) || !HEX_64_RE.test(sigHex)) {
    return false;
  }
  const expUnixSec = Number.parseInt(expStr, 10);
  const nowSec = Math.floor(nowMs / 1000);
  if (!Number.isSafeInteger(expUnixSec) || expUnixSec <= nowSec) {
    return false;
  }
  const expectedBuf = crypto.createHmac('sha256', secretBuf).update(`dd-gate-v1:${expStr}`).digest();
  const actualBuf = Buffer.from(sigHex.toLowerCase(), 'hex');
  if (actualBuf.length !== expectedBuf.length) {
    return false;
  }
  return crypto.timingSafeEqual(actualBuf, expectedBuf);
}

function buildGateCookieHeader(value, { maxAgeSec, secure }) {
  const attrs = [`${GATE_COOKIE_NAME}=${value}`, 'Path=/'];
  if (secure) {
    attrs.push('Secure');
  }
  attrs.push('HttpOnly', 'SameSite=Lax', `Max-Age=${maxAgeSec}`);
  return attrs.join('; ');
}

function createStructuredLogger(sink) {
  const write =
    typeof sink === 'function'
      ? sink
      : (line) => {
          process.stdout.write(`${line}\n`);
        };

  return function log(level, event, fields = {}) {
    const entry = {
      ts: new Date().toISOString(),
      level,
      event,
    };

    for (const [key, val] of Object.entries(fields)) {
      if (val === undefined) continue;
      if (REDACTED_LOG_KEYS.has(key.toLowerCase())) {
        continue;
      }
      if (typeof val === 'string' || typeof val === 'number' || typeof val === 'boolean' || val === null) {
        entry[key] = val;
      }
    }

    write(JSON.stringify(entry));
  };
}

function sendJson(res, statusCode, body, extraHeaders = {}) {
  const payload = Buffer.from(JSON.stringify(body), 'utf8');
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': payload.length,
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
    'X-Robots-Tag': 'noindex, nofollow, noarchive',
    ...extraHeaders,
  });
  res.end(payload);
}

function handleWindowsClientCors(req, res, method, header) {
  // The packaged Windows interface runs at Tauri's local WebView2 origin.
  // The receiver page uses these routes from the signaling origin itself.
  const appOrigin = 'http://tauri.localhost';
  res.setHeader('Vary', 'Origin');
  if (req.headers.origin !== appOrigin) return false;
  res.setHeader('Access-Control-Allow-Origin', appOrigin);
  if (req.method !== 'OPTIONS' || req.headers['access-control-request-method'] !== method) {
    return false;
  }
  res.writeHead(204, {
    'Access-Control-Allow-Methods': method,
    'Access-Control-Allow-Headers': header,
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
  });
  res.end();
  return true;
}

function readBoundedBody(req, maxBytes) {
  // Reject oversized Content-Length upfront BEFORE reading the stream
  const clHeader = req.headers['content-length'];
  if (clHeader !== undefined) {
    const parsedLen = Number(clHeader);
    if (!Number.isInteger(parsedLen) || parsedLen < 0) {
      const err = new Error('BAD_REQUEST');
      err.code = 'BAD_REQUEST';
      return Promise.reject(err);
    }
    if (parsedLen > maxBytes) {
      req.pause();
      const err = new Error('PAYLOAD_TOO_LARGE');
      err.code = 'PAYLOAD_TOO_LARGE';
      return Promise.reject(err);
    }
  }

  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let done = false;

    const cleanup = () => {
      req.removeListener('data', onData);
      req.removeListener('end', onEnd);
      req.removeListener('error', onError);
      req.removeListener('close', onClose);
    };

    const onData = (chunk) => {
      if (done) return;
      total += chunk.length;
      if (total > maxBytes) {
        done = true;
        cleanup();
        // Pause stream (do NOT destroy socket before 413 response flushes)
        req.pause();
        const err = new Error('PAYLOAD_TOO_LARGE');
        err.code = 'PAYLOAD_TOO_LARGE';
        reject(err);
        return;
      }
      chunks.push(chunk);
    };

    const onEnd = () => {
      if (done) return;
      done = true;
      cleanup();
      resolve(Buffer.concat(chunks, total));
    };

    const onError = (err) => {
      if (done) return;
      done = true;
      cleanup();
      reject(err);
    };

    const onClose = () => {
      if (done) return;
      done = true;
      cleanup();
      if (req.complete) {
        resolve(Buffer.concat(chunks, total));
      } else {
        const err = new Error('REQUEST_ABORTED');
        err.code = 'REQUEST_ABORTED';
        reject(err);
      }
    };

    req.on('data', onData);
    req.on('end', onEnd);
    req.on('error', onError);
    req.on('close', onClose);
  });
}

function validateRelayMessage(msg) {
  const { type } = msg;

  if (type === 'OFFER' || type === 'ANSWER') {
    if (typeof msg.sdp !== 'string' || msg.sdp.length === 0 || msg.sdp.length > MAX_SDP_LEN) {
      return { ok: false, message: `${type}.sdp must be a non-empty string up to ${MAX_SDP_LEN} chars` };
    }
    return { ok: true, payload: { type, sdp: msg.sdp } };
  }

  if (type === 'ICE_CANDIDATE') {
    if (typeof msg.candidate !== 'string' || msg.candidate.length > MAX_ICE_CANDIDATE_LEN) {
      return {
        ok: false,
        message: `ICE_CANDIDATE.candidate must be a string up to ${MAX_ICE_CANDIDATE_LEN} chars`,
      };
    }

    const out = { type: 'ICE_CANDIDATE', candidate: msg.candidate };

    if (msg.sdpMid !== undefined && msg.sdpMid !== null) {
      if (typeof msg.sdpMid !== 'string' || msg.sdpMid.length > MAX_SDP_MID_LEN) {
        return { ok: false, message: `ICE_CANDIDATE.sdpMid must be a string up to ${MAX_SDP_MID_LEN} chars` };
      }
      out.sdpMid = msg.sdpMid;
    } else if (msg.sdpMid === null) {
      out.sdpMid = null;
    }

    if (msg.sdpMLineIndex !== undefined && msg.sdpMLineIndex !== null) {
      if (
        typeof msg.sdpMLineIndex !== 'number' ||
        !Number.isInteger(msg.sdpMLineIndex) ||
        msg.sdpMLineIndex < 0 ||
        msg.sdpMLineIndex > 64
      ) {
        return { ok: false, message: 'ICE_CANDIDATE.sdpMLineIndex must be an integer between 0 and 64' };
      }
      out.sdpMLineIndex = msg.sdpMLineIndex;
    } else if (msg.sdpMLineIndex === null) {
      out.sdpMLineIndex = null;
    }

    return { ok: true, payload: out };
  }

  if (type === 'BYE') {
    const out = { type: 'BYE' };
    if (msg.reason !== undefined) {
      if (typeof msg.reason !== 'string' || msg.reason.length > MAX_BYE_REASON_LEN) {
        return { ok: false, message: `BYE.reason must be a string up to ${MAX_BYE_REASON_LEN} chars` };
      }
      out.reason = msg.reason;
    }
    return { ok: true, payload: out };
  }

  return { ok: false, message: 'Unsupported relay message type' };
}

/**
 * Create a self-contained DownDone signaling HTTP + WebSocket server.
 */
export function createSignalingServer(options = {}) {
  const log = createStructuredLogger(options.logger);
  const trustProxy = Boolean(options.trustProxy ?? false);
  const authTimeoutMs = options.authTimeoutMs ?? 10_000;
  const requireInitialReceiverAuth = options.requireInitialReceiverAuth === true;
  const sweepIntervalMs = options.sweepIntervalMs ?? 60_000;
  const nowFn = options.now ?? (() => Date.now());
  const sharePageCsp = buildShareCsp(options.cspConnectSrc ?? "'self'");
  const iceServers = parseIceServers(options.iceServers);
  const staticFiles = loadStaticAssets(options.publicDir ?? PUBLIC_DIR);
  const gatePinSha256Buf =
    options.gatePinSha256 !== undefined && options.gatePinSha256 !== null && options.gatePinSha256 !== ''
      ? parseHex256(options.gatePinSha256, 'gatePinSha256')
      : null;
  const gateCookieSecretBuf = gatePinSha256Buf
    ? options.gateCookieSecret !== undefined && options.gateCookieSecret !== null && options.gateCookieSecret !== ''
      ? parseHex256(options.gateCookieSecret, 'gateCookieSecret')
      : crypto.randomBytes(32)
    : null;
  const gateCookieSecure = options.gateCookieSecure !== false;
  const wsMessageRateLimit = {
    windowMs: options.wsMessageRateLimit?.windowMs ?? DEFAULT_WS_MESSAGE_RATE_LIMIT.windowMs,
    max: options.wsMessageRateLimit?.max ?? DEFAULT_WS_MESSAGE_RATE_LIMIT.max,
  };

  const rateLimiter = new RateLimiter({
    limits: options.rateLimits,
    maxKeysPerBucket: options.maxRateLimitKeys,
  });

  const sessionStore = new SessionStore({
    idleTTLMs: options.idleTTLMs,
    resumeWindowMs: options.resumeWindowMs,
    maxLifetimeMs: options.maxLifetimeMs,
    maxSessions: options.maxSessions,
    maxSessionsPerIp: options.maxSessionsPerIp,
    pendingTTLMs: options.pendingTTLMs,
    receiverHandshakeTimeoutMs: options.receiverHandshakeTimeoutMs,
    maxTombstones: options.maxTombstones,
    maxFailedAttempts: options.maxFailedAttempts,
    terminalRetentionMs: options.terminalRetentionMs,
    now: nowFn,
    onEvent: (event, fields) => log('info', event, fields),
  });

  const spaceStore = new SpaceStore({
    maxSpaces: options.maxSpaces,
    maxSpacesPerIp: options.maxSpacesPerIp,
    maxParticipants: options.maxSpaceParticipants,
    maxTombstones: options.maxTombstones,
    now: nowFn,
    onEvent: (event, fields) => log('info', event, fields),
  });

  const wsServer = new WebSocketServer({
    path: '/ws/v1/signal',
    maxMessageBytes: options.maxMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES,
    maxFragments: options.maxFragments,
    maxWritableBytes: options.maxWritableBytes,
    closeDestroyMs: options.closeDestroyMs,
    pingIntervalMs: options.pingIntervalMs,
  });

  const spaceWsServer = new WebSocketServer({
    path: '/ws/v1/spaces',
    maxMessageBytes: options.maxMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES,
    maxFragments: options.maxFragments,
    maxWritableBytes: options.maxWritableBytes,
    closeDestroyMs: options.closeDestroyMs,
    pingIntervalMs: options.pingIntervalMs,
  });

  async function handleHttpRequest(req, res) {
    const method = req.method || 'GET';
    const rawUrl = req.url || '/';
    const pathOnly = rawUrl.split('?')[0];
    const clientIp = extractClientIp(req, { trustProxy });

    // 1. GET /healthz (no session counts or internal state leakage)
    if (pathOnly === '/healthz') {
      if (method !== 'GET' && method !== 'HEAD') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'GET, HEAD' });
        return;
      }
      const body = Buffer.from('{"ok":true}', 'utf8');
      res.writeHead(200, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': body.length,
        'Cache-Control': 'no-store',
        'X-Content-Type-Options': 'nosniff',
        'X-Robots-Tag': 'noindex, nofollow, noarchive',
        'X-DownDone-Capabilities': CAPABILITIES_HEADER,
      });
      res.end(method === 'HEAD' ? undefined : body);
      return;
    }

    // 2. GET /robots.txt
    if (pathOnly === '/robots.txt') {
      if (method !== 'GET' && method !== 'HEAD') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'GET, HEAD' });
        return;
      }
      res.writeHead(200, {
        'Content-Type': 'text/plain; charset=utf-8',
        'Content-Length': ROBOTS_TXT.length,
        'X-Robots-Tag': 'noindex, nofollow, noarchive',
        'X-Content-Type-Options': 'nosniff',
      });
      res.end(method === 'HEAD' ? undefined : ROBOTS_TXT);
      return;
    }

    // Public legal notices must remain accessible without the optional PIN gate.
    const legalPage = staticFiles.legalPages.get(pathOnly);
    if (legalPage) {
      if (method !== 'GET' && method !== 'HEAD') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'GET, HEAD' });
        return;
      }
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Content-Length': legalPage.length,
        'Cache-Control': 'no-cache',
        'Referrer-Policy': 'no-referrer',
        'X-Content-Type-Options': 'nosniff',
        'Content-Security-Policy': sharePageCsp,
      });
      res.end(method === 'HEAD' ? undefined : legalPage);
      return;
    }

    // 2a. Custom PIN Gate endpoints (/_auth, /gate/page, /gate/api/login, /gate/api/logout)
    if (pathOnly === '/_auth') {
      if (method !== 'GET' && method !== 'HEAD') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'GET, HEAD' });
        return;
      }
      if (!gatePinSha256Buf) {
        res.writeHead(204, {
          'Cache-Control': 'no-store',
          'X-Content-Type-Options': 'nosniff',
        });
        res.end();
        return;
      }
      const cookieVal = extractCookieValue(req.headers.cookie, GATE_COOKIE_NAME);
      if (verifyGateToken(cookieVal, gateCookieSecretBuf, nowFn())) {
        res.writeHead(204, {
          'Cache-Control': 'no-store',
          'X-Content-Type-Options': 'nosniff',
        });
        res.end();
        return;
      }
      res.writeHead(401, {
        'Cache-Control': 'no-store',
        'X-Content-Type-Options': 'nosniff',
      });
      res.end();
      return;
    }

    if (pathOnly === '/gate/page') {
      if (method !== 'GET' && method !== 'HEAD') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'GET, HEAD' });
        return;
      }
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Content-Length': staticFiles.gateHtml.length,
        'Cache-Control': 'no-store',
        'X-Robots-Tag': 'noindex, nofollow, noarchive',
        'Referrer-Policy': 'no-referrer',
        'X-Content-Type-Options': 'nosniff',
        'Content-Security-Policy': sharePageCsp,
      });
      res.end(method === 'HEAD' ? undefined : staticFiles.gateHtml);
      return;
    }

    if (pathOnly === '/gate/api/login') {
      if (method !== 'POST') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'POST' });
        return;
      }

      const now = nowFn();
      const gateRate = rateLimiter.check('gateLogin', clientIp, now);
      if (!gateRate.allowed) {
        const retrySec = Math.max(1, Math.ceil(gateRate.retryAfterMs / 1000));
        log('warn', 'rate_limited', { bucket: 'gateLogin', route: '/gate/api/login' });
        sendJson(res, 429, { error: 'RATE_LIMITED' }, { 'Retry-After': String(retrySec) });
        return;
      }

      let parsed;
      try {
        const rawBody = await readBoundedBody(req, MAX_GATE_BODY_BYTES);
        parsed = JSON.parse(rawBody.toString('utf8'));
      } catch (err) {
        if (err?.code === 'REQUEST_ABORTED') {
          return;
        }
        if (err?.code === 'PAYLOAD_TOO_LARGE') {
          sendJson(res, 413, { error: 'PAYLOAD_TOO_LARGE' }, { Connection: 'close' });
          return;
        }
        sendJson(res, 400, { error: 'INVALID_JSON' });
        return;
      }

      if (
        parsed === null ||
        typeof parsed !== 'object' ||
        Array.isArray(parsed) ||
        typeof parsed.pin !== 'string' ||
        parsed.pin.length === 0 ||
        parsed.pin.length > 64
      ) {
        sendJson(res, 400, { error: 'INVALID_PAYLOAD' });
        return;
      }

      if (!gatePinSha256Buf) {
        sendJson(res, 200, { ok: true });
        return;
      }

      const pinHashBuf = crypto.createHash('sha256').update(parsed.pin, 'utf8').digest();
      if (!crypto.timingSafeEqual(pinHashBuf, gatePinSha256Buf)) {
        log('warn', 'gate_login_failed', { route: '/gate/api/login' });
        sendJson(res, 401, { error: 'INVALID_PIN' });
        return;
      }

      const expUnixSec = Math.floor(nowFn() / 1000) + GATE_COOKIE_MAX_AGE_SEC;
      const token = signGateToken(expUnixSec, gateCookieSecretBuf);
      const cookieHeader = buildGateCookieHeader(token, {
        maxAgeSec: GATE_COOKIE_MAX_AGE_SEC,
        secure: gateCookieSecure,
      });

      log('info', 'gate_login_ok', { route: '/gate/api/login' });
      sendJson(res, 200, { ok: true }, { 'Set-Cookie': cookieHeader });
      return;
    }

    if (pathOnly === '/gate/api/logout') {
      if (method !== 'POST') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'POST' });
        return;
      }
      const clearHeader = buildGateCookieHeader('', {
        maxAgeSec: 0,
        secure: gateCookieSecure,
      });
      sendJson(res, 200, { ok: true }, { 'Set-Cookie': clearHeader });
      return;
    }

    // 2b. GET / — App download landing page
    if (pathOnly === '/') {
      if (method !== 'GET' && method !== 'HEAD') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'GET, HEAD' });
        return;
      }
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Content-Length': staticFiles.indexHtml.length,
        'Cache-Control': 'no-store',
        'X-Robots-Tag': 'noindex, nofollow, noarchive',
        'Referrer-Policy': 'no-referrer',
        'X-Content-Type-Options': 'nosniff',
        'Content-Security-Policy': sharePageCsp,
      });
      res.end(method === 'HEAD' ? undefined : staticFiles.indexHtml);
      return;
    }

    // 2c. GET /assets/<file> — strictly allowlisted static assets (no traversal)
    if (pathOnly.startsWith('/assets/')) {
      const assetName = pathOnly.slice('/assets/'.length);
      const asset = staticFiles.assets.get(assetName);
      if (!asset) {
        sendJson(res, 404, { error: 'NOT_FOUND' });
        return;
      }
      if (method !== 'GET' && method !== 'HEAD') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'GET, HEAD' });
        return;
      }
      res.writeHead(200, {
        'Content-Type': asset.contentType,
        'Content-Length': asset.body.length,
        'Cache-Control': 'no-cache',
        'X-Robots-Tag': 'noindex, nofollow, noarchive',
        'Referrer-Policy': 'no-referrer',
        'X-Content-Type-Options': 'nosniff',
        'Content-Security-Policy': sharePageCsp,
      });
      res.end(method === 'HEAD' ? undefined : asset.body);
      return;
    }

    // 3. GET /s/:id — identical static share receiver HTML, NEVER inspects/mutates sessionStore
    // Intentionally not logged to stdout to prevent unauthenticated bot log-flooding.
    if (/^\/s\/[^/]+$/.test(pathOnly)) {
      if (method !== 'GET' && method !== 'HEAD') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'GET, HEAD' });
        return;
      }
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Content-Length': staticFiles.shareHtml.length,
        'Cache-Control': 'no-store',
        'X-Robots-Tag': 'noindex, nofollow, noarchive',
        'Referrer-Policy': 'no-referrer',
        'X-Content-Type-Options': 'nosniff',
        'Content-Security-Policy': sharePageCsp,
      });
      res.end(method === 'HEAD' ? undefined : staticFiles.shareHtml);
      return;
    }

    // 4. POST /api/v1/sessions
    if (pathOnly === '/api/v1/sessions') {
      if (handleWindowsClientCors(req, res, 'POST', 'Content-Type')) return;
      if (method !== 'POST') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'POST' });
        return;
      }

      const now = nowFn();
      const restRate = rateLimiter.check('rest', clientIp, now);
      if (!restRate.allowed) {
        const retrySec = Math.max(1, Math.ceil(restRate.retryAfterMs / 1000));
        log('warn', 'rate_limited', { bucket: 'rest', route: '/api/v1/sessions' });
        sendJson(res, 429, { error: 'RATE_LIMITED' }, { 'Retry-After': String(retrySec) });
        return;
      }

      const createRate = rateLimiter.check('sessionCreate', clientIp, now);
      if (!createRate.allowed) {
        const retrySec = Math.max(1, Math.ceil(createRate.retryAfterMs / 1000));
        log('warn', 'rate_limited', { bucket: 'sessionCreate', route: '/api/v1/sessions' });
        sendJson(res, 429, { error: 'RATE_LIMITED' }, { 'Retry-After': String(retrySec) });
        return;
      }

      let initialReceiverKey;
      let durationHours;
      try {
        const rawBody = await readBoundedBody(req, MAX_HTTP_BODY_BYTES);
        if (rawBody.length > 0) {
          let parsed;
          try {
            parsed = JSON.parse(rawBody.toString('utf8'));
          } catch {
            sendJson(res, 400, { error: 'INVALID_JSON' });
            return;
          }
          if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
            sendJson(res, 400, { error: 'INVALID_PAYLOAD' });
            return;
          }
          if (Object.hasOwn(parsed, 'initialReceiverKey')) {
            if (typeof parsed.initialReceiverKey !== 'string' || !/^[0-9a-f]{64}$/i.test(parsed.initialReceiverKey)) {
              sendJson(res, 400, { error: 'INVALID_INITIAL_RECEIVER_KEY' });
              return;
            }
            initialReceiverKey = Buffer.from(parsed.initialReceiverKey, 'hex');
          }
          if (Object.hasOwn(parsed, 'durationHours')) {
            if (parsed.durationHours === null) {
              durationHours = null;
            } else if (
              Number.isInteger(parsed.durationHours) &&
              parsed.durationHours >= 1 &&
              parsed.durationHours <= MAX_CUSTOM_DURATION_HOURS
            ) {
              durationHours = parsed.durationHours;
            } else {
              sendJson(res, 400, { error: 'INVALID_DURATION_HOURS' });
              return;
            }
          }
        }
      } catch (err) {
        if (err?.code === 'REQUEST_ABORTED') {
          return;
        }
        if (err?.code === 'PAYLOAD_TOO_LARGE') {
          // Flush 413 cleanly with Connection: close before closing socket
          sendJson(res, 413, { error: 'PAYLOAD_TOO_LARGE' }, { Connection: 'close' });
          return;
        }
        sendJson(res, 400, { error: 'BAD_REQUEST' });
        return;
      }

      if (requireInitialReceiverAuth && !initialReceiverKey) {
        sendJson(res, 400, { error: 'INITIAL_RECEIVER_AUTH_REQUIRED' });
        return;
      }
      const created = sessionStore.createSession({ clientIp, initialReceiverKey, durationHours });
      if (!created.ok) {
        initialReceiverKey?.fill(0);
        if (created.code === 'SESSION_QUOTA_EXCEEDED') {
          sendJson(res, 429, { error: created.code });
          return;
        }
        log('warn', 'session_capacity_exceeded', {});
        sendJson(res, 503, { error: 'CAPACITY_EXCEEDED' });
        return;
      }

      sendJson(res, 201, created.response);
      return;
    }

    // 5. DELETE /api/v1/sessions/:id
    const deleteMatch = /^\/api\/v1\/sessions\/([^/]+)$/.exec(pathOnly);
    if (deleteMatch) {
      if (handleWindowsClientCors(req, res, 'DELETE', 'Authorization')) return;
      if (method !== 'DELETE') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'DELETE' });
        return;
      }

      const now = nowFn();
      const restRate = rateLimiter.check('rest', clientIp, now);
      if (!restRate.allowed) {
        const retrySec = Math.max(1, Math.ceil(restRate.retryAfterMs / 1000));
        log('warn', 'rate_limited', { bucket: 'rest', route: '/api/v1/sessions/:id' });
        sendJson(res, 429, { error: 'RATE_LIMITED' }, { 'Retry-After': String(retrySec) });
        return;
      }

      const authHeader = req.headers.authorization;
      if (typeof authHeader !== 'string' || !authHeader.startsWith('Bearer ')) {
        sendJson(res, 401, { error: 'UNAUTHORIZED' });
        return;
      }

      const token = authHeader.slice('Bearer '.length).trim();
      const sessionId = deleteMatch[1];
      const revoked = sessionStore.revokeByToken(sessionId, token);
      if (!revoked.ok) {
        log('warn', 'session_revoke_unauthorized', { route: '/api/v1/sessions/:id' });
        sendJson(res, 401, { error: 'UNAUTHORIZED' });
        return;
      }

      sendJson(res, 200, { ok: true, state: 'revoked' });
      return;
    }

    // 6. GET /space/:spaceId — Shared Spaces CSP-compliant shell (fragment never hits server)
    if (/^\/space\/[^/]+$/.test(pathOnly)) {
      if (method !== 'GET' && method !== 'HEAD') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'GET, HEAD' });
        return;
      }
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Content-Length': staticFiles.spaceHtml.length,
        'Cache-Control': 'no-store',
        'X-Robots-Tag': 'noindex, nofollow, noarchive',
        'Referrer-Policy': 'no-referrer',
        'X-Content-Type-Options': 'nosniff',
        'Content-Security-Policy': sharePageCsp,
        'X-DownDone-Capabilities': CAPABILITIES_HEADER,
      });
      res.end(method === 'HEAD' ? undefined : staticFiles.spaceHtml);
      return;
    }

    // 7. POST /api/v1/spaces — create ephemeral room for Shared Space (zero catalog/secrets)
    if (pathOnly === '/api/v1/spaces') {
      if (handleWindowsClientCors(req, res, 'POST', 'Content-Type')) return;
      if (method !== 'POST') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'POST' });
        return;
      }
      const now = nowFn();
      const restRate = rateLimiter.check('rest', clientIp, now);
      if (!restRate.allowed) {
        const retrySec = Math.max(1, Math.ceil(restRate.retryAfterMs / 1000));
        sendJson(res, 429, { error: 'RATE_LIMITED' }, { 'Retry-After': String(retrySec) });
        return;
      }
      const spaceRate = rateLimiter.check('spaceCreate', clientIp, now);
      if (!spaceRate.allowed) {
        const retrySec = Math.max(1, Math.ceil(spaceRate.retryAfterMs / 1000));
        sendJson(res, 429, { error: 'RATE_LIMITED' }, { 'Retry-After': String(retrySec) });
        return;
      }

      let parsed;
      try {
        const rawBody = await readBoundedBody(req, MAX_HTTP_BODY_BYTES);
        parsed = JSON.parse(rawBody.toString('utf8'));
      } catch (err) {
        if (err?.code === 'REQUEST_ABORTED') return;
        if (err?.code === 'PAYLOAD_TOO_LARGE') {
          sendJson(res, 413, { error: 'PAYLOAD_TOO_LARGE' }, { Connection: 'close' });
          return;
        }
        sendJson(res, 400, { error: 'INVALID_JSON' });
        return;
      }
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        sendJson(res, 400, { error: 'INVALID_PAYLOAD' });
        return;
      }

      const created = spaceStore.createRoom({
        spaceId: parsed.spaceId,
        organizerDeviceId: parsed.organizerDeviceId,
        organizerPublicKeyB64: parsed.organizerPublicKeyB64,
        expiresAtMs: parsed.expiresAtMs ?? null,
        clientIp,
      });
      if (!created.ok) {
        const status =
          created.code === 'CAPACITY_EXCEEDED'
            ? 503
            : created.code === 'SPACE_QUOTA_EXCEEDED'
              ? 429
              : created.code === 'SPACE_EXISTS' || created.code === 'SPACE_CLOSED'
                ? 409
                : 400;
        sendJson(res, status, { error: created.code, message: created.message }, {
          'X-DownDone-Capabilities': CAPABILITIES_HEADER,
        });
        return;
      }

      sendJson(
        res,
        201,
        {
          spaceId: created.spaceId,
          hostToken: created.hostToken,
          expiresAtMs: created.expiresAtMs,
          iceServers,
        },
        { 'X-DownDone-Capabilities': CAPABILITIES_HEADER },
      );
      return;
    }

    // 8. GET /api/v1/spaces/:id/status
    const spaceStatusMatch = /^\/api\/v1\/spaces\/([^/]+)\/status$/.exec(pathOnly);
    if (spaceStatusMatch) {
      if (handleWindowsClientCors(req, res, 'GET', 'Content-Type')) return;
      if (method !== 'GET' && method !== 'HEAD') {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: 'GET, HEAD' });
        return;
      }
      const status = spaceStore.getRoomStatus(spaceStatusMatch[1]);
      sendJson(res, 200, status, { 'X-DownDone-Capabilities': CAPABILITIES_HEADER });
      return;
    }

    // 9. Host-only lifecycle. DELETE is permanent; pause retains the room.
    const control = /^\/api\/v1\/spaces\/([^/]+)(?:\/(pause|reopen|save))?$/.exec(pathOnly);
    if (control) {
      const [, spaceId, action = 'delete'] = control;
      const requiredMethod = action === 'delete' ? 'DELETE' : 'POST';
      if (handleWindowsClientCors(req, res, requiredMethod, 'Authorization, Content-Type')) return;
      if (method !== requiredMethod) {
        sendJson(res, 405, { error: 'METHOD_NOT_ALLOWED' }, { Allow: requiredMethod });
        return;
      }
      const rate = rateLimiter.check('rest', clientIp, nowFn());
      if (!rate.allowed) {
        sendJson(res, 429, { error: 'RATE_LIMITED' }, { 'Retry-After': String(Math.ceil(rate.retryAfterMs / 1000)) });
        return;
      }
      const authHeader = req.headers.authorization;
      if (typeof authHeader !== 'string' || !authHeader.startsWith('Bearer ')) {
        sendJson(res, 401, { error: 'UNAUTHORIZED' });
        return;
      }
      const token = authHeader.slice('Bearer '.length).trim();
      const result = spaceStore.changeRoom(spaceId, token, action);
      if (!result.ok) {
        const status = result.code === 'UNAUTHORIZED' ? 401 : result.code === 'SPACE_NOT_FOUND' ? 404 : 410;
        sendJson(res, status, { error: result.code });
        return;
      }
      const body = action === 'delete' ? result : { state: result.state, expiresAtMs: result.expiresAtMs };
      sendJson(res, 200, body, { 'X-DownDone-Capabilities': CAPABILITIES_HEADER });
      return;
    }

    sendJson(res, 404, { error: 'NOT_FOUND' });
  }

  wsServer.on('connection', (ws) => {
    const nonce = crypto.randomBytes(32).toString('hex'); // 256-bit replay-proof challenge
    const wsState = {
      nonce,
      authenticated: false,
      role: null,
      sessionId: null,
      sessionTag: null,
      authTimer: null,
      msgTimestamps: [],
    };

    if (authTimeoutMs > 0) {
      wsState.authTimer = setTimeout(() => {
        if (!wsState.authenticated && !ws.closed) {
          ws.sendJson({ type: 'ERROR', code: 'AUTH_TIMEOUT', message: 'Authentication timed out' });
          ws.close(4008, 'AUTH_TIMEOUT');
        }
      }, authTimeoutMs);
      wsState.authTimer.unref();
    }

    // Immediately issue fresh per-connection challenge nonce
    ws.sendJson({ type: 'CHALLENGE', nonce });

    ws.on('protocolError', ({ code, reason }) => {
      log('warn', 'ws_protocol_error', {
        code,
        reason,
        sessionTag: wsState.sessionTag ?? undefined,
      });
    });

    ws.on('close', () => {
      if (wsState.authTimer) {
        clearTimeout(wsState.authTimer);
        wsState.authTimer = null;
      }
      if (wsState.authenticated && wsState.sessionId && wsState.role) {
        const result = sessionStore.handleDisconnect(wsState.sessionId, wsState.role, ws);
        if (result?.peer) {
          result.peer.sendJson(result.event);
        }
        log('info', 'ws_disconnected', {
          role: wsState.role,
          sessionTag: wsState.sessionTag ?? undefined,
        });
      }
    });

    ws.on('message', (rawText) => {
      // Enforce per-connection post-auth message rate limit
      if (wsState.authenticated && wsMessageRateLimit.max > 0) {
        const now = nowFn();
        const cutoff = now - wsMessageRateLimit.windowMs;
        let firstValid = 0;
        while (firstValid < wsState.msgTimestamps.length && wsState.msgTimestamps[firstValid] <= cutoff) {
          firstValid += 1;
        }
        if (firstValid > 0) {
          wsState.msgTimestamps = wsState.msgTimestamps.slice(firstValid);
        }
        if (wsState.msgTimestamps.length >= wsMessageRateLimit.max) {
          log('warn', 'rate_limited', {
            bucket: 'wsMessage',
            role: wsState.role,
            sessionTag: wsState.sessionTag,
          });
          ws.sendJson({ type: 'ERROR', code: 'RATE_LIMITED', message: 'Message rate limit exceeded' });
          ws.close(4029, 'RATE_LIMITED');
          return;
        }
        wsState.msgTimestamps.push(now);
      }

      let msg;
      try {
        msg = JSON.parse(rawText);
      } catch {
        ws.sendJson({ type: 'ERROR', code: 'INVALID_JSON', message: 'Message must be valid JSON' });
        ws.close(1003, 'INVALID_JSON');
        return;
      }

      if (msg === null || typeof msg !== 'object' || Array.isArray(msg) || typeof msg.type !== 'string') {
        ws.sendJson({ type: 'ERROR', code: 'INVALID_MESSAGE', message: 'Message must be an object with type' });
        return;
      }

      // Unauthenticated connections may ONLY authenticate
      if (!wsState.authenticated) {
        const authRate = rateLimiter.check('wsAuth', ws.clientIp, nowFn());
        if (!authRate.allowed) {
          log('warn', 'rate_limited', { bucket: 'wsAuth' });
          ws.sendJson({ type: 'ERROR', code: 'RATE_LIMITED', message: 'Too many authentication attempts' });
          ws.close(4029, 'RATE_LIMITED');
          return;
        }

        if (msg.type === 'AUTH_SENDER') {
          const res = sessionStore.authenticateSender(msg.sessionId, wsState.nonce, msg.proof, ws);
          if (!res.ok) {
            log('warn', 'ws_auth_failed', { role: 'sender', code: res.code });
            ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
            ws.close(4001, res.code);
            return;
          }

          wsState.authenticated = true;
          wsState.role = 'sender';
          wsState.sessionId = res.session.sessionId;
          wsState.sessionTag = res.session.sessionTag;
          if (wsState.authTimer) {
            clearTimeout(wsState.authTimer);
            wsState.authTimer = null;
          }

          log('info', 'ws_auth_ok', { role: 'sender', sessionTag: wsState.sessionTag, state: res.session.state });
          ws.sendJson({
            type: 'AUTH_OK',
            role: 'sender',
            sessionId: res.session.sessionId,
            state: res.session.state,
            ...(res.session.resumeExpiresAt !== null
              ? { resumeExpiresAt: new Date(res.session.resumeExpiresAt).toISOString() }
              : {}),
            iceServers,
          });
          if (res.session.receiverSocket) {
            ws.sendJson({
              type: 'PEER_CONNECTED',
              role: 'receiver',
              ...(res.session.receiverPeerId ? { peerId: res.session.receiverPeerId } : {}),
            });
          }
          return;
        }

        if (msg.type === 'AUTH_RECEIVER') {
          let res;
          if (msg.mode === 'initial') {
            res = sessionStore.authenticateReceiverInitial(msg.sessionId, wsState.nonce, msg.proof, ws);
          } else if (msg.mode === 'resume') {
            res = sessionStore.authenticateReceiverResume(msg.sessionId, wsState.nonce, msg.proof, ws);
          } else {
            ws.sendJson({ type: 'ERROR', code: 'INVALID_AUTH_MODE', message: 'mode must be initial or resume' });
            ws.close(4001, 'INVALID_AUTH_MODE');
            return;
          }

          if (!res.ok) {
            log('warn', 'ws_auth_failed', { role: 'receiver', mode: msg.mode, code: res.code });
            ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
            ws.close(4001, res.code);
            return;
          }

          wsState.authenticated = true;
          wsState.role = 'receiver';
          wsState.sessionId = res.session.sessionId;
          wsState.sessionTag = res.session.sessionTag;
          if (wsState.authTimer) {
            clearTimeout(wsState.authTimer);
            wsState.authTimer = null;
          }

          log('info', 'ws_auth_ok', {
            role: 'receiver',
            mode: msg.mode,
            sessionTag: wsState.sessionTag,
            state: res.session.state,
          });
          ws.sendJson({
            type: 'AUTH_OK',
            role: 'receiver',
            mode: msg.mode,
            sessionId: res.session.sessionId,
            state: res.session.state,
            peerId: res.peerId,
            senderOnline: Boolean(res.session.senderSocket),
            iceServers,
          });

          if (res.session.senderSocket) {
            if (msg.mode === 'resume') {
              res.session.senderSocket.sendJson({ type: 'PEER_RESUMED', peerId: res.peerId });
            } else {
              res.session.senderSocket.sendJson({ type: 'PEER_JOINED', mode: 'initial', peerId: res.peerId });
            }
          }
          return;
        }

        ws.sendJson({ type: 'ERROR', code: 'UNAUTHENTICATED', message: 'Authenticate before sending messages' });
        ws.close(4001, 'UNAUTHENTICATED');
        return;
      }

      // Reject re-authentication on an already-authenticated socket
      if (msg.type === 'AUTH_SENDER' || msg.type === 'AUTH_RECEIVER') {
        ws.sendJson({ type: 'ERROR', code: 'ALREADY_AUTHENTICATED', message: 'Socket already authenticated' });
        return;
      }

      // Prevent cross-session targeting on ANY post-auth message
      if (
        (msg.sessionId !== undefined && msg.sessionId !== wsState.sessionId) ||
        (msg.targetSessionId !== undefined && msg.targetSessionId !== wsState.sessionId)
      ) {
        log('warn', 'ws_cross_session_blocked', { role: wsState.role, sessionTag: wsState.sessionTag });
        ws.sendJson({
          type: 'ERROR',
          code: 'CROSS_SESSION_FORBIDDEN',
          message: 'Cross-session messaging is forbidden',
        });
        return;
      }

      // Sender-only control messages
      if (msg.type === 'CLAIM') {
        if (wsState.role !== 'sender') {
          ws.sendJson({ type: 'ERROR', code: 'FORBIDDEN', message: 'Only sender can CLAIM' });
          return;
        }
        const res = sessionStore.claim(wsState.sessionId, ws, msg.resumeAuthKey, msg.peerId);
        if (!res.ok) {
          ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
          return;
        }
        ws.sendJson({ type: 'CLAIMED', state: res.session.state });
        return;
      }

      if (msg.type === 'TRANSFER_STARTED') {
        if (wsState.role !== 'sender') {
          ws.sendJson({ type: 'ERROR', code: 'FORBIDDEN', message: 'Only sender can send TRANSFER_STARTED' });
          return;
        }
        const res = sessionStore.markTransferStarted(wsState.sessionId, ws);
        if (!res.ok) {
          ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
          return;
        }
        ws.sendJson({ type: 'STATE_CHANGED', state: res.session.state });
        return;
      }

      if (msg.type === 'TRANSFER_INTERRUPTED') {
        if (wsState.role !== 'sender') {
          ws.sendJson({ type: 'ERROR', code: 'FORBIDDEN', message: 'Only sender can send TRANSFER_INTERRUPTED' });
          return;
        }
        const res = sessionStore.markTransferInterrupted(wsState.sessionId, ws);
        if (!res.ok) {
          ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
          return;
        }
        ws.sendJson({
          type: 'STATE_CHANGED',
          state: res.session.state,
          resumeExpiresAt: res.session.resumeExpiresAt !== null
            ? new Date(res.session.resumeExpiresAt).toISOString()
            : null,
        });
        return;
      }

      if (msg.type === 'COMPLETE') {
        if (wsState.role !== 'sender') {
          ws.sendJson({ type: 'ERROR', code: 'FORBIDDEN', message: 'Only sender can COMPLETE' });
          return;
        }
        const res = sessionStore.complete(wsState.sessionId, ws);
        if (!res.ok) {
          ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
        }
        return;
      }

      if (msg.type === 'AUTH_REJECTED') {
        if (wsState.role !== 'sender') {
          ws.sendJson({ type: 'ERROR', code: 'FORBIDDEN', message: 'Only sender can report AUTH_REJECTED' });
          return;
        }
        const res = sessionStore.recordAuthRejected(wsState.sessionId, ws);
        if (!res.ok) {
          ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
          return;
        }
        if (!res.revoked) {
          ws.sendJson({
            type: 'AUTH_REJECTED_ACK',
            failedAttempts: res.failedAttempts,
            remainingAttempts: res.remainingAttempts,
          });
        }
        return;
      }

      // Strictly allowlisted peer-to-peer relay messages within the SAME session
      if (RELAY_TYPES.has(msg.type)) {
        const validated = validateRelayMessage(msg);
        if (!validated.ok) {
          ws.sendJson({ type: 'ERROR', code: 'INVALID_PAYLOAD', message: validated.message });
          return;
        }

        const target = sessionStore.getPeerSocket(wsState.sessionId, wsState.role, ws);
        if (!target.ok) {
          ws.sendJson({ type: 'ERROR', code: target.code, message: 'Peer is not available' });
          return;
        }

        target.peer.sendJson(validated.payload);
        log('info', 'ws_relay', {
          type: validated.payload.type,
          from: wsState.role,
          sessionTag: target.sessionTag,
        });
        return;
      }

      // Reject any non-allowlisted message type
      log('warn', 'ws_unsupported_type', {
        role: wsState.role,
        sessionTag: wsState.sessionTag,
      });
      ws.sendJson({
        type: 'ERROR',
        code: 'UNSUPPORTED_MESSAGE_TYPE',
        message: 'Message type is not allowlisted',
      });
    });
  });

  spaceWsServer.on('connection', (ws) => {
    const nonce = crypto.randomBytes(32).toString('hex');
    const wsState = {
      nonce,
      authenticated: false,
      epoch: spaceStore.sessionEpoch,
      role: null, // 'host' | 'peer'
      spaceId: null,
      peerId: null,
      authTimer: null,
      msgTimestamps: [],
    };

    if (authTimeoutMs > 0) {
      wsState.authTimer = setTimeout(() => {
        if (!wsState.authenticated && !ws.closed) {
          ws.sendJson({ type: 'ERROR', code: 'AUTH_TIMEOUT', message: 'Authentication timed out' });
          ws.close(4008, 'AUTH_TIMEOUT');
        }
      }, authTimeoutMs);
      wsState.authTimer.unref();
    }

    ws.sendJson({ type: 'CHALLENGE', nonce });

    ws.on('close', () => {
      if (wsState.authTimer) {
        clearTimeout(wsState.authTimer);
        wsState.authTimer = null;
      }
      if (wsState.authenticated && wsState.spaceId) {
        spaceStore.handleDisconnect(wsState.spaceId, wsState.role, wsState.peerId, ws);
      }
    });

    ws.on('message', (rawText) => {
      if (wsState.authenticated && wsMessageRateLimit.max > 0) {
        const now = nowFn();
        const cutoff = now - wsMessageRateLimit.windowMs;
        let firstValid = 0;
        while (firstValid < wsState.msgTimestamps.length && wsState.msgTimestamps[firstValid] <= cutoff) {
          firstValid += 1;
        }
        if (firstValid > 0) {
          wsState.msgTimestamps = wsState.msgTimestamps.slice(firstValid);
        }
        if (wsState.msgTimestamps.length >= wsMessageRateLimit.max) {
          ws.sendJson({ type: 'ERROR', code: 'RATE_LIMITED', message: 'Message rate limit exceeded' });
          ws.close(4029, 'RATE_LIMITED');
          return;
        }
        wsState.msgTimestamps.push(now);
      }

      let msg;
      try {
        msg = JSON.parse(rawText);
      } catch {
        ws.sendJson({ type: 'ERROR', code: 'INVALID_JSON', message: 'Message must be valid JSON' });
        ws.close(1003, 'INVALID_JSON');
        return;
      }

      if (msg === null || typeof msg !== 'object' || Array.isArray(msg) || typeof msg.type !== 'string') {
        ws.sendJson({ type: 'ERROR', code: 'INVALID_MESSAGE', message: 'Message must be an object with type' });
        return;
      }

      if (!wsState.authenticated) {
        const authRate = rateLimiter.check('wsAuth', ws.clientIp, nowFn());
        if (!authRate.allowed) {
          ws.sendJson({ type: 'ERROR', code: 'RATE_LIMITED', message: 'Too many authentication attempts' });
          ws.close(4029, 'RATE_LIMITED');
          return;
        }

        if (msg.type === 'SPACE_AUTH_HOST') {
          const res = spaceStore.authenticateHost(msg.spaceId, wsState.nonce, msg.proof, ws, wsState.epoch);
          if (!res.ok) {
            ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
            ws.close(4001, res.code);
            return;
          }
          wsState.authenticated = true;
          wsState.role = 'host';
          wsState.spaceId = res.room.spaceId;
          wsState.peerId = res.room.organizerDeviceId;
          if (wsState.authTimer) {
            clearTimeout(wsState.authTimer);
            wsState.authTimer = null;
          }
          ws.sendJson({
            type: 'SPACE_HOST_OK',
            spaceId: res.room.spaceId,
            organizerDeviceId: res.room.organizerDeviceId,
            iceServers,
            pendingPeers: res.pendingPeers,
            admittedPeers: res.admittedPeers,
          });
          return;
        }

        if (msg.type === 'SPACE_JOIN') {
          const joinKey = `${ws.clientIp}:${String(msg.spaceId || '')}`;
          const joinRate = rateLimiter.check('spaceJoin', joinKey, nowFn());
          if (!joinRate.allowed) {
            ws.sendJson({ type: 'ERROR', code: 'RATE_LIMITED', message: 'Too many join attempts' });
            ws.close(4029, 'RATE_LIMITED');
            return;
          }
          const res = spaceStore.requestJoin(
            msg.spaceId,
            {
              deviceId: msg.deviceId,
              publicKeyB64: msg.publicKeyB64,
              displayName: msg.displayName,
              inviteId: msg.inviteId,
              isGuest: msg.isGuest,
              membership: msg.membership,
              signature: msg.signature,
              nonce: wsState.nonce,
              proof: msg.proof,
            },
            ws,
            wsState.epoch,
          );
          if (!res.ok) {
            ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
            ws.close(res.code === 'SPACE_EXPIRED' ? 4002 : res.code === 'SPACE_CLOSED' ? 4010 : 4003, res.code);
            return;
          }
          wsState.authenticated = true;
          wsState.role = 'peer';
          wsState.spaceId = res.room.spaceId;
          wsState.peerId = res.peer.peerId;
          if (wsState.authTimer) {
            clearTimeout(wsState.authTimer);
            wsState.authTimer = null;
          }
          ws.sendJson({
            type: 'SPACE_JOIN_PENDING',
            spaceId: res.room.spaceId,
            peerId: res.peer.peerId,
            iceServers,
          });
          return;
        }

        ws.sendJson({ type: 'ERROR', code: 'UNAUTHENTICATED', message: 'Authenticate before sending messages' });
        ws.close(4001, 'UNAUTHENTICATED');
        return;
      }

      if (msg.spaceId !== undefined && msg.spaceId !== wsState.spaceId) {
        ws.sendJson({ type: 'ERROR', code: 'CROSS_SPACE_FORBIDDEN', message: 'Cross-space messaging is forbidden' });
        return;
      }

      if (msg.type === 'SPACE_APPROVAL_PENDING') {
        const res = spaceStore.notifyApprovalPending(wsState.spaceId, ws, msg.peerId, msg.requestId);
        if (!res.ok) {
          ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
        }
        return;
      }

      if (msg.type === 'SPACE_ADMIT_PEER') {
        const res = spaceStore.admitPeer(wsState.spaceId, ws, msg.peerId, msg.role, msg.requestId);
        if (!res.ok) {
          ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
        }
        return;
      }

      if (msg.type === 'SPACE_DENY_PEER' || msg.type === 'SPACE_REVOKE_PEER') {
        const res = spaceStore.denyOrRevokePeer(wsState.spaceId, ws, msg.peerId, msg.reason, msg.requestId, msg.type === 'SPACE_REVOKE_PEER');
        if (!res.ok) {
          ws.sendJson({ type: 'ERROR', code: res.code, message: res.message });
        }
        return;
      }

      if (SPACE_RELAY_TYPES.has(msg.type)) {
        const baseType = msg.type.slice('SPACE_'.length);
        const validated = validateRelayMessage({ ...msg, type: baseType });
        if (!validated.ok) {
          ws.sendJson({ type: 'ERROR', code: 'INVALID_PAYLOAD', message: validated.message });
          return;
        }
        const relayed = spaceStore.relaySignal(wsState.spaceId, wsState.peerId, ws, {
          ...validated.payload,
          ...(msg.type === 'SPACE_ANSWER' && typeof msg.signature === 'string' &&
              /^[A-Za-z0-9_-]{86}$/.test(msg.signature) ? { signature: msg.signature } : {}),
          type: msg.type,
          toPeerId: msg.toPeerId,
        });
        if (!relayed.ok) {
          ws.sendJson({ type: 'ERROR', code: relayed.code, message: relayed.message });
        }
        return;
      }

      ws.sendJson({
        type: 'ERROR',
        code: 'UNSUPPORTED_MESSAGE_TYPE',
        message: 'Message type is not allowlisted',
      });
    });
  });

  const server = http.createServer((req, res) => {
    handleHttpRequest(req, res).catch(() => {
      if (!res.headersSent) {
        sendJson(res, 500, { error: 'INTERNAL_ERROR' });
      } else {
        res.end();
      }
    });
  });

  server.on('upgrade', (req, socket, head) => {
    const clientIp = extractClientIp(req, { trustProxy });
    const upgradePath = (req.url || '/').split('?')[0];
    const targetServer = upgradePath === '/ws/v1/spaces' ? spaceWsServer : wsServer;
    targetServer.handleUpgrade(req, socket, head, {
      clientIp,
      rateCheck: () => {
        const result = rateLimiter.check('wsConnect', clientIp, nowFn());
        if (!result.allowed) {
          log('warn', 'rate_limited', { bucket: 'wsConnect', route: upgradePath });
        }
        return result;
      },
    });
  });

  let sweepTimer = null;
  if (sweepIntervalMs > 0) {
    sweepTimer = setInterval(() => {
      const now = nowFn();
      sessionStore.sweep(now);
      spaceStore.sweep(now);
      rateLimiter.sweep(now);
    }, sweepIntervalMs);
    sweepTimer.unref();
  }

  return {
    server,
    sessionStore,
    spaceStore,
    wsServer,
    spaceWsServer,
    rateLimiter,
    start(port = 8780, host = '127.0.0.1') {
      return new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(port, host, () => {
          server.removeListener('error', reject);
          const addr = server.address();
          log('info', 'server_started', {
            host: typeof addr === 'object' && addr ? addr.address : host,
            port: typeof addr === 'object' && addr ? addr.port : port,
          });
          resolve(addr);
        });
      });
    },
    stop() {
      if (sweepTimer) {
        clearInterval(sweepTimer);
        sweepTimer = null;
      }
      sessionStore.shutdown();
      spaceStore.shutdown();
      wsServer.closeAll();
      spaceWsServer.closeAll();
      return new Promise((resolve) => {
        if (!server.listening) {
          resolve();
          return;
        }
        server.close(() => {
          log('info', 'server_stopped', {});
          resolve();
        });
      });
    },
    address() {
      return server.address();
    },
  };
}
