import { createSignalingServer } from './server.mjs';
import {
  DEFAULT_IDLE_TTL_MS,
  DEFAULT_MAX_LIFETIME_MS,
  DEFAULT_MAX_SESSIONS,
  DEFAULT_MAX_SESSIONS_PER_IP,
  DEFAULT_PENDING_TTL_MS,
  DEFAULT_RECEIVER_HANDSHAKE_TIMEOUT_MS,
  DEFAULT_RESUME_WINDOW_MS,
} from './session-store.mjs';
import { DEFAULT_MAX_MESSAGE_BYTES } from './ws-server.mjs';

function parsePositiveInt(value, fallback) {
  if (value === undefined || value === '') return fallback;
  const parsed = Number.parseInt(value, 10);
  if (!Number.isFinite(parsed) || parsed <= 0) {
    return fallback;
  }
  return parsed;
}

const host = process.env.HOST || '127.0.0.1';
const port = parsePositiveInt(process.env.PORT, 8780);
const idleTTLMs = parsePositiveInt(process.env.IDLE_TTL_MS, DEFAULT_IDLE_TTL_MS);
const resumeWindowMs = parsePositiveInt(process.env.RESUME_WINDOW_MS, DEFAULT_RESUME_WINDOW_MS);
const maxLifetimeMs = parsePositiveInt(process.env.MAX_LIFETIME_MS, DEFAULT_MAX_LIFETIME_MS);
const maxSessions = parsePositiveInt(process.env.MAX_SESSIONS, DEFAULT_MAX_SESSIONS);
const maxSessionsPerIp = parsePositiveInt(process.env.MAX_SESSIONS_PER_IP, DEFAULT_MAX_SESSIONS_PER_IP);
const pendingTTLMs = parsePositiveInt(process.env.PENDING_TTL_MS, DEFAULT_PENDING_TTL_MS);
const receiverHandshakeTimeoutMs = parsePositiveInt(process.env.RECEIVER_HANDSHAKE_TIMEOUT_MS, DEFAULT_RECEIVER_HANDSHAKE_TIMEOUT_MS);
const requireInitialReceiverAuth = process.env.REQUIRE_INITIAL_RECEIVER_AUTH === 'true' || process.env.REQUIRE_INITIAL_RECEIVER_AUTH === '1';
const maxMessageBytes = parsePositiveInt(process.env.MAX_MESSAGE_BYTES, DEFAULT_MAX_MESSAGE_BYTES);
const trustProxy = process.env.TRUST_PROXY === 'true' || process.env.TRUST_PROXY === '1';
const stunUrls = process.env.STUN_URLS || '';
const gatePinSha256 = process.env.GATE_PIN_SHA256?.trim() || undefined;
const gateCookieSecret = process.env.GATE_COOKIE_SECRET?.trim() || undefined;

const app = createSignalingServer({
  idleTTLMs,
  resumeWindowMs,
  maxLifetimeMs,
  maxSessions,
  maxSessionsPerIp,
  pendingTTLMs,
  receiverHandshakeTimeoutMs,
  requireInitialReceiverAuth,
  maxMessageBytes,
  trustProxy,
  iceServers: stunUrls,
  gatePinSha256,
  gateCookieSecret,
});

await app.start(port, host);

let shuttingDown = false;
async function handleSignal() {
  if (shuttingDown) return;
  shuttingDown = true;
  await app.stop();
  process.exit(0);
}

process.on('SIGINT', handleSignal);
process.on('SIGTERM', handleSignal);
