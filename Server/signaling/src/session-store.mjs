import crypto from 'node:crypto';

export const DEFAULT_IDLE_TTL_MS = 24 * 60 * 60 * 1000; // 24 hours
export const DEFAULT_RESUME_WINDOW_MS = 6 * 60 * 60 * 1000; // 6 hours (21_600_000 ms)
export const DEFAULT_MAX_LIFETIME_MS = 48 * 60 * 60 * 1000; // 48 hours absolute ceiling
export const MAX_CUSTOM_DURATION_HOURS = 87_600; // 10 years
export const DEFAULT_MAX_SESSIONS = 1000;
export const DEFAULT_MAX_SESSIONS_PER_IP = 32;
export const DEFAULT_PENDING_TTL_MS = 60_000;
export const DEFAULT_RECEIVER_HANDSHAKE_TIMEOUT_MS = 60_000;
export const DEFAULT_MAX_FAILED_ATTEMPTS = 5;
export const DEFAULT_TERMINAL_RETENTION_MS = 60 * 60 * 1000; // 1 hour key-free tombstone

const HEX_64_RE = /^[0-9a-fA-F]{64}$/;
const SESSION_ID_RE = /^[A-Za-z0-9_-]{16,64}$/;
const TERMINAL_STATES = new Set(['completed', 'revoked', 'expired']);

export function sha256Buffer(input) {
  return crypto.createHash('sha256').update(input, 'utf8').digest();
}

export function computeHmacHex(keyBuffer, nonce) {
  return crypto.createHmac('sha256', keyBuffer).update(nonce, 'utf8').digest('hex');
}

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

function terminalErrorCode(state) {
  if (state === 'completed') return 'SESSION_COMPLETED';
  if (state === 'revoked') return 'SESSION_REVOKED';
  return 'SESSION_EXPIRED';
}

function makeSessionTag(sessionId) {
  return crypto.createHash('sha256').update(sessionId, 'utf8').digest('hex').slice(0, 8);
}

function scrubBuffer(buf) {
  if (Buffer.isBuffer(buf)) {
    buf.fill(0);
  }
}

export class SessionStore {
  /**
   * @param {object} [options]
   * @param {number} [options.idleTTLMs]
   * @param {number} [options.resumeWindowMs]
   * @param {number} [options.maxLifetimeMs]
   * @param {number} [options.maxSessions]
   * @param {number} [options.maxTombstones]
   * @param {number} [options.maxFailedAttempts]
   * @param {number} [options.terminalRetentionMs]
   * @param {() => number} [options.now]
   * @param {(event: string, fields?: object) => void} [options.onEvent]
   */
  constructor(options = {}) {
    this.idleTTLMs = options.idleTTLMs ?? DEFAULT_IDLE_TTL_MS;
    this.resumeWindowMs = options.resumeWindowMs ?? DEFAULT_RESUME_WINDOW_MS;
    this.maxLifetimeMs = options.maxLifetimeMs ?? DEFAULT_MAX_LIFETIME_MS;
    this.maxSessions = options.maxSessions ?? DEFAULT_MAX_SESSIONS;
    this.maxSessionsPerIp = options.maxSessionsPerIp ?? DEFAULT_MAX_SESSIONS_PER_IP;
    this.pendingTTLMs = options.pendingTTLMs ?? DEFAULT_PENDING_TTL_MS;
    this.receiverHandshakeTimeoutMs = options.receiverHandshakeTimeoutMs ?? DEFAULT_RECEIVER_HANDSHAKE_TIMEOUT_MS;
    this.maxTombstones = options.maxTombstones ?? this.maxSessions * 2;
    this.maxFailedAttempts = options.maxFailedAttempts ?? DEFAULT_MAX_FAILED_ATTEMPTS;
    this.terminalRetentionMs = options.terminalRetentionMs ?? DEFAULT_TERMINAL_RETENTION_MS;
    this.now = options.now ?? (() => Date.now());
    this.onEvent = options.onEvent ?? (() => {});
    /** @type {Map<string, object>} */
    this.sessions = new Map();
    /** @type {Set<string>} FIFO order of terminal tombstones */
    this._tombstoneOrder = new Set();
    this._activeCount = 0;
    this._activeByIp = new Map();
  }

  activeSessionCount() {
    return this._activeCount;
  }

  tombstoneCount() {
    return this._tombstoneOrder.size;
  }

  /**
   * Create a new one-time session.
   * Returns plaintext senderToken ONCE; stores only SHA-256(senderToken).
   */
  createSession({ clientIp, initialReceiverKey, durationHours } = {}) {
    const now = this.now();
    const ipCount = () => this._activeByIp.get(clientIp) ?? 0;
    if (this._activeCount >= this.maxSessions || ipCount() >= this.maxSessionsPerIp) {
      this.sweep(now);
      if (this._activeCount >= this.maxSessions) {
        return { ok: false, code: 'CAPACITY_EXCEEDED' };
      }
      if (ipCount() >= this.maxSessionsPerIp) {
        return { ok: false, code: 'SESSION_QUOTA_EXCEEDED' };
      }
    }

    let idleExpiresAt;
    let hardExpiresAt;
    let resumeWindowMs;
    let unlimited = false;
    if (durationHours === undefined) {
      idleExpiresAt = now + this.idleTTLMs;
      hardExpiresAt = now + this.maxLifetimeMs;
      resumeWindowMs = this.resumeWindowMs;
    } else if (durationHours === null) {
      idleExpiresAt = null;
      hardExpiresAt = null;
      resumeWindowMs = null;
      unlimited = true;
    } else if (
      Number.isInteger(durationHours) &&
      durationHours >= 1 &&
      durationHours <= MAX_CUSTOM_DURATION_HOURS
    ) {
      const durationMs = durationHours * 60 * 60 * 1000;
      idleExpiresAt = now + durationMs;
      hardExpiresAt = now + durationMs;
      resumeWindowMs = durationMs;
    } else {
      return { ok: false, code: 'INVALID_DURATION_HOURS' };
    }

    const sessionId = crypto.randomBytes(16).toString('base64url'); // 128-bit
    const senderToken = crypto.randomBytes(32).toString('base64url'); // 256-bit
    const senderTokenHash = sha256Buffer(senderToken);
    const sessionTag = makeSessionTag(sessionId);

    const session = {
      sessionId,
      sessionTag,
      state: 'created',
      createdAt: now,
      clientIp,
      pendingExpiresAt: now + this.pendingTTLMs,
      idleExpiresAt,
      hardExpiresAt,
      resumeWindowMs,
      unlimited,
      resumeExpiresAt: null,
      claimedAt: null,
      terminalAt: null,
      senderTokenHash,
      initialReceiverKey: initialReceiverKey ?? null,
      resumeAuthKey: null,
      senderSocket: null,
      receiverSocket: null,
      receiverPeerId: null,
      receiverHandshakeExpiresAt: null,
      failedAttempts: 0,
    };

    this.sessions.set(sessionId, session);
    this._activeCount += 1;
    if (clientIp !== undefined) {
      this._activeByIp.set(clientIp, ipCount() + 1);
    }
    this.onEvent('session_created', { sessionTag });

    return {
      ok: true,
      sessionTag,
      response: {
        sessionId,
        senderToken,
        idleExpiresAt: idleExpiresAt !== null ? new Date(idleExpiresAt).toISOString() : null,
        resumeWindowSeconds: resumeWindowMs !== null ? Math.floor(resumeWindowMs / 1000) : null,
        unlimited,
        ...(initialReceiverKey ? { initialReceiverAuth: true } : {}),
      },
    };
  }

  /**
   * Revoke session via REST DELETE using Bearer senderToken.
   */
  revokeByToken(sessionId, senderToken) {
    if (typeof sessionId !== 'string' || !SESSION_ID_RE.test(sessionId)) {
      return { ok: false };
    }
    if (typeof senderToken !== 'string' || senderToken.length === 0 || senderToken.length > 256) {
      return { ok: false };
    }

    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session) {
      return { ok: false };
    }

    this._checkExpiration(session, now);
    if (TERMINAL_STATES.has(session.state) || !session.senderTokenHash) {
      return { ok: false };
    }

    const providedHash = sha256Buffer(senderToken);
    if (
      providedHash.length !== session.senderTokenHash.length ||
      !crypto.timingSafeEqual(session.senderTokenHash, providedHash)
    ) {
      return { ok: false };
    }

    this._transitionTerminal(session, 'revoked', 4003, 'SESSION_REVOKED', now, {
      reason: 'REVOKED_BY_SENDER',
    });
    return { ok: true, sessionTag: session.sessionTag };
  }

  /**
   * Authenticate sender over WebSocket using HMAC-SHA256(SHA-256(senderToken), nonce).
   * Supports sender reconnect while session is non-terminal.
   */
  authenticateSender(sessionId, nonce, proofHex, ws) {
    if (typeof sessionId !== 'string' || !SESSION_ID_RE.test(sessionId)) {
      return { ok: false, code: 'SESSION_NOT_FOUND', message: 'Invalid session ID' };
    }

    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session) {
      return { ok: false, code: 'SESSION_NOT_FOUND', message: 'Session not found' };
    }

    this._checkExpiration(session, now);
    if (TERMINAL_STATES.has(session.state)) {
      return {
        ok: false,
        code: terminalErrorCode(session.state),
        message: `Session is ${session.state}`,
      };
    }

    if (!session.senderTokenHash) {
      return { ok: false, code: 'INVALID_AUTH', message: 'Authentication failed' };
    }

    const expected = crypto.createHmac('sha256', session.senderTokenHash).update(nonce, 'utf8').digest();
    if (!timingSafeHexEqual(expected, proofHex)) {
      return { ok: false, code: 'INVALID_AUTH', message: 'Invalid sender proof' };
    }

    const previousSender = session.senderSocket;
    session.pendingExpiresAt = null;
    session.senderSocket = ws;
    if (previousSender && previousSender !== ws) {
      previousSender.close(4009, 'SENDER_REPLACED');
    }

    return { ok: true, session };
  }

  /**
   * Authenticate receiver in initial mode (atomic single-receiver lock).
   * Assigns a fresh peerId to prevent TOCTOU receiver-swap before CLAIM.
   */
  authenticateReceiverInitial(sessionId, nonce, proofHex, ws) {
    if (typeof sessionId !== 'string' || !SESSION_ID_RE.test(sessionId)) {
      return { ok: false, code: 'SESSION_NOT_FOUND', message: 'Invalid session ID' };
    }

    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session) {
      return { ok: false, code: 'SESSION_NOT_FOUND', message: 'Session not found' };
    }

    this._checkExpiration(session, now);
    if (TERMINAL_STATES.has(session.state)) {
      return {
        ok: false,
        code: terminalErrorCode(session.state),
        message: `Session is ${session.state}`,
      };
    }

    if (session.state !== 'created') {
      return {
        ok: false,
        code: 'SESSION_ALREADY_CLAIMED',
        message: 'Session has already been claimed',
      };
    }

    if (session.initialReceiverKey) {
      const expected = crypto.createHmac('sha256', session.initialReceiverKey).update(nonce, 'utf8').digest();
      if (!timingSafeHexEqual(expected, proofHex)) {
        return { ok: false, code: 'INVALID_AUTH', message: 'Invalid initial receiver proof' };
      }
    }

    if (!session.senderSocket) {
      return {
        ok: false,
        code: 'SENDER_OFFLINE',
        message: 'Sender is not currently connected',
      };
    }

    if (session.receiverSocket !== null) {
      return {
        ok: false,
        code: 'SESSION_BUSY',
        message: 'Another receiver is currently handshaking',
      };
    }

    const peerId = crypto.randomBytes(16).toString('hex');
    // Synchronous atomic assignment in single-threaded JS event loop
    session.receiverSocket = ws;
    session.receiverPeerId = peerId;
    session.receiverHandshakeExpiresAt = now + this.receiverHandshakeTimeoutMs;
    return { ok: true, session, peerId };
  }

  /**
   * Authenticate receiver in resume mode using replay-proof HMAC-SHA256(resumeAuthKey, nonce).
   */
  authenticateReceiverResume(sessionId, nonce, proofHex, ws) {
    if (typeof sessionId !== 'string' || !SESSION_ID_RE.test(sessionId)) {
      return { ok: false, code: 'SESSION_NOT_FOUND', message: 'Invalid session ID' };
    }

    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session) {
      return { ok: false, code: 'SESSION_NOT_FOUND', message: 'Session not found' };
    }

    this._checkExpiration(session, now);
    if (TERMINAL_STATES.has(session.state)) {
      return {
        ok: false,
        code: terminalErrorCode(session.state),
        message: `Session is ${session.state}`,
      };
    }

    if (session.state === 'created' || !session.resumeAuthKey) {
      return {
        ok: false,
        code: 'RESUME_NOT_AVAILABLE',
        message: 'Session has not been claimed for resume',
      };
    }

    if (session.receiverSocket !== null) {
      return {
        ok: false,
        code: 'SESSION_BUSY',
        message: 'A receiver is already connected',
      };
    }

    if (session.resumeExpiresAt !== null && now >= session.resumeExpiresAt) {
      this._transitionTerminal(session, 'expired', 4008, 'SESSION_EXPIRED', now, {
        reason: 'RESUME_WINDOW_EXPIRED',
      });
      return {
        ok: false,
        code: 'SESSION_EXPIRED',
        message: 'Resume window has expired',
      };
    }

    const expected = crypto.createHmac('sha256', session.resumeAuthKey).update(nonce, 'utf8').digest();
    if (!timingSafeHexEqual(expected, proofHex)) {
      return {
        ok: false,
        code: 'INVALID_AUTH',
        message: 'Invalid resume proof',
      };
    }

    const peerId = crypto.randomBytes(16).toString('hex');
    session.receiverSocket = ws;
    session.receiverPeerId = peerId;
    session.state = 'transferring';
    session.resumeExpiresAt = null;
    this.onEvent('session_resumed', { sessionTag: session.sessionTag, state: session.state });

    return { ok: true, session, peerId };
  }

  /**
   * Atomic CLAIM from authenticated sender: created -> claimed.
   * Requires `peerId` matching the currently attached initial receiver to prevent TOCTOU swap.
   */
  claim(sessionId, ws, resumeAuthKeyHex, peerId) {
    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session || session.senderSocket !== ws) {
      return { ok: false, code: 'FORBIDDEN', message: 'Not authorized for session' };
    }

    this._checkExpiration(session, now);
    if (TERMINAL_STATES.has(session.state)) {
      return {
        ok: false,
        code: terminalErrorCode(session.state),
        message: `Session is ${session.state}`,
      };
    }

    if (typeof resumeAuthKeyHex !== 'string' || !HEX_64_RE.test(resumeAuthKeyHex)) {
      return {
        ok: false,
        code: 'INVALID_PAYLOAD',
        message: 'resumeAuthKey must be a 64-character hex string',
      };
    }

    if (typeof peerId !== 'string' || peerId.length === 0 || peerId.length > 64) {
      return {
        ok: false,
        code: 'INVALID_PAYLOAD',
        message: 'CLAIM requires peerId matching PEER_JOINED',
      };
    }

    if (session.state !== 'created') {
      return {
        ok: false,
        code: 'SESSION_ALREADY_CLAIMED',
        message: 'Session is already claimed',
      };
    }

    if (session.receiverSocket === null || session.receiverPeerId === null) {
      return {
        ok: false,
        code: 'NO_RECEIVER',
        message: 'Cannot claim session without an attached receiver',
      };
    }

    if (session.receiverPeerId !== peerId) {
      return {
        ok: false,
        code: 'PEER_MISMATCH',
        message: 'Attached receiver changed before CLAIM',
      };
    }

    session.resumeAuthKey = Buffer.from(resumeAuthKeyHex, 'hex');
    session.state = 'claimed';
    session.claimedAt = now;
    session.receiverHandshakeExpiresAt = null;
    scrubBuffer(session.initialReceiverKey);
    session.initialReceiverKey = null;
    this.onEvent('session_claimed', { sessionTag: session.sessionTag, state: session.state });

    return { ok: true, session };
  }

  /**
   * Sender marks transfer started: claimed -> transferring.
   */
  markTransferStarted(sessionId, ws) {
    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session || session.senderSocket !== ws) {
      return { ok: false, code: 'FORBIDDEN', message: 'Not authorized for session' };
    }

    this._checkExpiration(session, now);
    if (TERMINAL_STATES.has(session.state)) {
      return {
        ok: false,
        code: terminalErrorCode(session.state),
        message: `Session is ${session.state}`,
      };
    }

    if (session.state !== 'claimed' && session.state !== 'transferring') {
      return {
        ok: false,
        code: 'INVALID_STATE',
        message: `Cannot start transfer from state ${session.state}`,
      };
    }

    session.state = 'transferring';
    return { ok: true, session };
  }

  /**
   * Sender explicitly marks transfer interrupted: claimed/transferring -> interrupted.
   */
  markTransferInterrupted(sessionId, ws) {
    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session || session.senderSocket !== ws) {
      return { ok: false, code: 'FORBIDDEN', message: 'Not authorized for session' };
    }

    this._checkExpiration(session, now);
    if (TERMINAL_STATES.has(session.state)) {
      return {
        ok: false,
        code: terminalErrorCode(session.state),
        message: `Session is ${session.state}`,
      };
    }

    if (session.state !== 'claimed' && session.state !== 'transferring' && session.state !== 'interrupted') {
      return {
        ok: false,
        code: 'INVALID_STATE',
        message: `Cannot interrupt transfer from state ${session.state}`,
      };
    }

    session.state = 'interrupted';
    if (session.resumeWindowMs !== null) {
      const nextResume = now + session.resumeWindowMs;
      session.resumeExpiresAt = session.hardExpiresAt !== null
        ? Math.min(nextResume, session.hardExpiresAt)
        : nextResume;
    } else {
      session.resumeExpiresAt = null;
    }

    const oldReceiver = session.receiverSocket;
    session.receiverSocket = null;
    session.receiverPeerId = null;
    if (oldReceiver) {
      oldReceiver.close(4002, 'TRANSFER_INTERRUPTED');
    }

    this.onEvent('session_interrupted', { sessionTag: session.sessionTag });
    return { ok: true, session };
  }

  /**
   * Sender completes transfer -> terminal completed, closes sockets, scrubs keys.
   */
  complete(sessionId, ws) {
    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session || session.senderSocket !== ws) {
      return { ok: false, code: 'FORBIDDEN', message: 'Not authorized for session' };
    }

    this._checkExpiration(session, now);
    if (TERMINAL_STATES.has(session.state)) {
      return {
        ok: false,
        code: terminalErrorCode(session.state),
        message: `Session is ${session.state}`,
      };
    }

    this._transitionTerminal(session, 'completed', 4000, 'SESSION_COMPLETED', now);
    return { ok: true, sessionTag: session.sessionTag };
  }

  /**
   * Sender reports E2E handshake authentication failure.
   * Auto-revokes session at maxFailedAttempts (default 5).
   */
  recordAuthRejected(sessionId, ws) {
    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session || session.senderSocket !== ws) {
      return { ok: false, code: 'FORBIDDEN', message: 'Not authorized for session' };
    }

    this._checkExpiration(session, now);
    if (TERMINAL_STATES.has(session.state)) {
      return {
        ok: false,
        code: terminalErrorCode(session.state),
        message: `Session is ${session.state}`,
      };
    }

    session.failedAttempts += 1;

    // Disconnect failing receiver if still in pre-claim handshake
    if (session.state === 'created' && session.receiverSocket) {
      const badReceiver = session.receiverSocket;
      session.receiverSocket = null;
      session.receiverPeerId = null;
      session.receiverHandshakeExpiresAt = null;
      badReceiver.sendJson({ type: 'ERROR', code: 'AUTH_REJECTED', message: 'Peer rejected authentication' });
      badReceiver.close(4003, 'AUTH_REJECTED');
    }

    if (session.failedAttempts >= this.maxFailedAttempts) {
      this._transitionTerminal(session, 'revoked', 4003, 'SESSION_REVOKED', now, {
        reason: 'MAX_AUTH_FAILURES',
      });
      return {
        ok: true,
        revoked: true,
        failedAttempts: session.failedAttempts,
        remainingAttempts: 0,
      };
    }

    this.onEvent('session_auth_rejected', {
      sessionTag: session.sessionTag,
      failedAttempts: session.failedAttempts,
    });

    return {
      ok: true,
      revoked: false,
      failedAttempts: session.failedAttempts,
      remainingAttempts: this.maxFailedAttempts - session.failedAttempts,
    };
  }

  /**
   * Look up the peer socket for an authenticated sender or receiver of the SAME session.
   */
  getPeerSocket(sessionId, role, ws) {
    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session) return { ok: false, code: 'SESSION_NOT_FOUND' };

    this._checkExpiration(session, now);
    if (TERMINAL_STATES.has(session.state)) {
      return { ok: false, code: terminalErrorCode(session.state) };
    }

    if (role === 'sender') {
      if (session.senderSocket !== ws) return { ok: false, code: 'FORBIDDEN' };
      if (!session.receiverSocket) return { ok: false, code: 'PEER_NOT_CONNECTED' };
      return { ok: true, peer: session.receiverSocket, sessionTag: session.sessionTag };
    }

    if (role === 'receiver') {
      if (session.receiverSocket !== ws) return { ok: false, code: 'FORBIDDEN' };
      if (!session.senderSocket) return { ok: false, code: 'PEER_NOT_CONNECTED' };
      return { ok: true, peer: session.senderSocket, sessionTag: session.sessionTag };
    }

    return { ok: false, code: 'FORBIDDEN' };
  }

  /**
   * Handle WebSocket disconnect for an authenticated socket.
   */
  handleDisconnect(sessionId, role, ws) {
    const now = this.now();
    const session = this.sessions.get(sessionId);
    if (!session || TERMINAL_STATES.has(session.state)) {
      return null;
    }

    if (role === 'sender' && session.senderSocket === ws) {
      session.senderSocket = null;
      return {
        sessionTag: session.sessionTag,
        peer: session.receiverSocket,
        event: { type: 'PEER_DISCONNECTED', role: 'sender', state: session.state },
      };
    }

    if (role === 'receiver' && session.receiverSocket === ws) {
      session.receiverSocket = null;
      session.receiverPeerId = null;
      session.receiverHandshakeExpiresAt = null;
      if (session.state === 'claimed' || session.state === 'transferring') {
        session.state = 'interrupted';
        if (session.resumeWindowMs !== null) {
          const nextResume = now + session.resumeWindowMs;
          session.resumeExpiresAt = session.hardExpiresAt !== null
            ? Math.min(nextResume, session.hardExpiresAt)
            : nextResume;
        } else {
          session.resumeExpiresAt = null;
        }
        this.onEvent('session_interrupted', { sessionTag: session.sessionTag });
        return {
          sessionTag: session.sessionTag,
          peer: session.senderSocket,
          event: {
            type: 'PEER_DISCONNECTED',
            role: 'receiver',
            state: 'interrupted',
            resumeExpiresAt: session.resumeExpiresAt !== null
              ? new Date(session.resumeExpiresAt).toISOString()
              : null,
          },
        };
      }

      return {
        sessionTag: session.sessionTag,
        peer: session.senderSocket,
        event: { type: 'PEER_DISCONNECTED', role: 'receiver', state: session.state },
      };
    }

    return null;
  }

  /**
   * Sweep expired sessions and old terminal tombstones.
   */
  sweep(now = this.now()) {
    let expiredCount = 0;
    let purgedCount = 0;

    for (const [id, session] of this.sessions.entries()) {
      const wasTerminal = TERMINAL_STATES.has(session.state);
      if (!wasTerminal) {
        this._checkExpiration(session, now);
        if (session.state === 'expired') {
          expiredCount += 1;
        }
      }

      if (
        TERMINAL_STATES.has(session.state) &&
        session.terminalAt !== null &&
        now - session.terminalAt >= this.terminalRetentionMs
      ) {
        this.sessions.delete(id);
        this._tombstoneOrder.delete(id);
        purgedCount += 1;
      }
    }

    return { expiredCount, purgedCount };
  }

  /**
   * Cleanly close all active sockets and scrub all secret hashes/keys.
   */
  shutdown() {
    for (const session of this.sessions.values()) {
      const s = session.senderSocket;
      const r = session.receiverSocket;
      session.senderSocket = null;
      session.receiverSocket = null;
      session.receiverPeerId = null;
      scrubBuffer(session.senderTokenHash);
      scrubBuffer(session.initialReceiverKey);
      scrubBuffer(session.resumeAuthKey);
      session.senderTokenHash = null;
      session.initialReceiverKey = null;
      session.resumeAuthKey = null;
      if (s) s.close(1001, 'SERVER_SHUTDOWN');
      if (r) r.close(1001, 'SERVER_SHUTDOWN');
    }
    this.sessions.clear();
    this._tombstoneOrder.clear();
    this._activeCount = 0;
    this._activeByIp.clear();
  }

  _checkExpiration(session, now) {
    if (TERMINAL_STATES.has(session.state)) {
      return;
    }

    // Absolute lifetime ceiling applies across ALL non-terminal states
    if (session.hardExpiresAt !== null && now >= session.hardExpiresAt) {
      this._transitionTerminal(session, 'expired', 4008, 'SESSION_EXPIRED', now, {
        reason: 'MAX_LIFETIME_EXCEEDED',
      });
      return;
    }

    if (session.pendingExpiresAt !== null && now >= session.pendingExpiresAt) {
      this._transitionTerminal(session, 'expired', 4008, 'SESSION_EXPIRED', now, {
        reason: 'SENDER_AUTH_TIMEOUT',
      });
      return;
    }

    if (session.state === 'created' && session.idleExpiresAt !== null && now >= session.idleExpiresAt) {
      this._transitionTerminal(session, 'expired', 4008, 'SESSION_EXPIRED', now, {
        reason: 'IDLE_TTL_EXPIRED',
      });
    } else if (
      session.state === 'interrupted' &&
      session.resumeExpiresAt !== null &&
      now >= session.resumeExpiresAt
    ) {
      this._transitionTerminal(session, 'expired', 4008, 'SESSION_EXPIRED', now, {
        reason: 'RESUME_WINDOW_EXPIRED',
      });
    } else if (session.receiverHandshakeExpiresAt !== null && now >= session.receiverHandshakeExpiresAt) {
      const receiver = session.receiverSocket;
      const result = this.handleDisconnect(session.sessionId, 'receiver', receiver);
      result?.peer?.sendJson(result.event);
      receiver?.sendJson({ type: 'ERROR', code: 'HANDSHAKE_TIMEOUT', message: 'Receiver handshake timed out' });
      receiver?.close(4008, 'HANDSHAKE_TIMEOUT');
    }
  }

  _transitionTerminal(session, terminalState, closeCode, closeReason, now, extra = {}) {
    if (TERMINAL_STATES.has(session.state)) {
      return;
    }

    session.state = terminalState;
    session.terminalAt = now;
    this._activeCount = Math.max(0, this._activeCount - 1);
    if (session.clientIp !== undefined) {
      const count = this._activeByIp.get(session.clientIp) ?? 0;
      if (count <= 1) {
        this._activeByIp.delete(session.clientIp);
      } else {
        this._activeByIp.set(session.clientIp, count - 1);
      }
      session.clientIp = undefined;
    }

    // Immediately scrub all auth hashes and keys
    scrubBuffer(session.senderTokenHash);
    scrubBuffer(session.initialReceiverKey);
    scrubBuffer(session.resumeAuthKey);
    session.senderTokenHash = null;
    session.initialReceiverKey = null;
    session.resumeAuthKey = null;

    // Detach sockets BEFORE closing so close listeners cannot trigger interrupted transitions
    const senderWs = session.senderSocket;
    const receiverWs = session.receiverSocket;
    session.senderSocket = null;
    session.receiverSocket = null;
    session.receiverPeerId = null;

    // Track tombstone FIFO and enforce hard tombstone cap
    this._tombstoneOrder.add(session.sessionId);
    while (this._tombstoneOrder.size > this.maxTombstones) {
      const oldestId = this._tombstoneOrder.values().next().value;
      if (oldestId === undefined) break;
      this._tombstoneOrder.delete(oldestId);
      this.sessions.delete(oldestId);
    }

    const notice = { type: closeReason, ...(extra.reason ? { reason: extra.reason } : {}) };
    if (senderWs) {
      senderWs.sendJson(notice);
      senderWs.close(closeCode, closeReason);
    }
    if (receiverWs) {
      receiverWs.sendJson(notice);
      receiverWs.close(closeCode, closeReason);
    }

    this.onEvent(`session_${terminalState}`, {
      sessionTag: session.sessionTag,
      ...(extra.reason ? { reason: extra.reason } : {}),
    });
  }
}
