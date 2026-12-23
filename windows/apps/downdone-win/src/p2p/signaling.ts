/**
 * DownDone-P2P-v1 Signaling REST + WebSocket client.
 * Enforces strict STUN-only ICE policy.
 */

import {
  DEFAULT_SIGNALING_ORIGIN,
  bytesToHex,
  computeSenderAuthProof,
  computeSignalingInitialProof,
  computeSignalingProofFromAuthKey,
  computeSignalingResumeProof,
  deriveInitialReceiverKey,
  sanitizeStunOnlyIceServers,
  zeroize,
} from './crypto';
import type { PeerRole, StunIceServer } from './crypto';

export interface CreatedSignalingSession {
  sessionId: string;
  senderToken: string;
  idleExpiresAt: string | null;
  resumeWindowSeconds: number | null;
  unlimited: boolean;
}

export interface SignalingEvents {
  onAuthOk: (info: {
    role: PeerRole;
    sessionId: string;
    state: string;
    iceServers: StunIceServer[];
    peerId?: string;
    senderOnline?: boolean;
  }) => void;
  onPeerJoined?: (info: { mode: 'initial' | 'resume'; peerId?: string }) => void;
  onPeerDisconnected?: (payload?: { state?: string; resumeExpiresAt?: string | null }) => void;
  onStateChanged?: (payload: { state: string; resumeExpiresAt?: string | null }) => void;
  onOffer?: (sdp: string) => void;
  onAnswer?: (sdp: string) => void;
  onIceCandidate?: (init: RTCIceCandidateInit) => void;
  onBye?: (reason?: string) => void;
  onSessionTerminal?: (event: 'SESSION_REVOKED' | 'SESSION_EXPIRED' | 'SESSION_COMPLETED') => void;
  onError: (code: string, message: string) => void;
  onClose?: (wasClean: boolean) => void;
}

export type SignalingAuthConfig =
  | {
      role: 'sender';
      origin: string;
      sessionId: string;
      senderToken: string;
    }
  | {
      role: 'receiver';
      origin: string;
      sessionId: string;
      mode: 'initial' | 'resume';
      secretBytes: Uint8Array;
      resumeTokenBytes?: Uint8Array | null;
      resumeAuthKeyBytes?: Uint8Array | null;
    };

function normalizeOrigin(origin: string): string {
  const url = new URL(origin || DEFAULT_SIGNALING_ORIGIN);
  if (url.protocol !== 'https:' && url.protocol !== 'http:') {
    throw new Error('Invalid signaling origin');
  }
  return url.origin;
}

function toWsUrl(origin: string): string {
  const url = new URL(normalizeOrigin(origin));
  const proto = url.protocol === 'https:' ? 'wss:' : 'ws:';
  return `${proto}//${url.host}/ws/v1/signal`;
}

export async function createSignalingSession(
  secretBytes: Uint8Array,
  origin: string = DEFAULT_SIGNALING_ORIGIN,
  durationHours?: number | null,
): Promise<CreatedSignalingSession> {
  const base = normalizeOrigin(origin);
  const key = await deriveInitialReceiverKey(secretBytes);
  const payload: Record<string, unknown> = { initialReceiverKey: bytesToHex(key) };
  if (durationHours !== undefined) {
    payload.durationHours = durationHours;
  }
  const body = JSON.stringify(payload);
  zeroize(key);
  const res = await fetch(`${base}/api/v1/sessions`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body,
  });
  const data = (await res.json().catch(() => null)) as Record<string, unknown> | null;
  if (!res.ok || !data || typeof data.sessionId !== 'string' || typeof data.senderToken !== 'string') {
    const code = data && typeof data.error === 'string' ? data.error : `HTTP_${res.status}`;
    throw new Error(`Signaling session creation failed: ${code}`);
  }
  if (data.initialReceiverAuth !== true) {
    await revokeSignalingSession(base, data.sessionId, data.senderToken).catch(() => {});
    throw new Error('The signaling server must be updated.');
  }
  return {
    sessionId: data.sessionId,
    senderToken: data.senderToken,
    idleExpiresAt: typeof data.idleExpiresAt === 'string' ? data.idleExpiresAt : null,
    resumeWindowSeconds: typeof data.resumeWindowSeconds === 'number' ? data.resumeWindowSeconds : null,
    unlimited: data.unlimited === true,
  };
}

export async function revokeSignalingSession(
  origin: string,
  sessionId: string,
  senderToken: string,
): Promise<void> {
  const base = normalizeOrigin(origin);
  await fetch(`${base}/api/v1/sessions/${encodeURIComponent(sessionId)}`, {
    method: 'DELETE',
    headers: { Authorization: `Bearer ${senderToken}` },
  }).catch(() => {});
}

export class SignalingClient {
  private readonly config: SignalingAuthConfig;
  private readonly events: SignalingEvents;
  private ws: WebSocket | null = null;
  private closed = false;
  private authenticated = false;
  private msgQueue: Promise<void> = Promise.resolve();
  private pendingClaim: {
    resolve: () => void;
    reject: (err: Error) => void;
  } | null = null;

  constructor(config: SignalingAuthConfig, events: SignalingEvents) {
    this.config = config;
    this.events = events;
  }

  connect(): void {
    if (this.closed || this.ws) return;
    const wsUrl = toWsUrl(this.config.origin);
    const socket = new WebSocket(wsUrl);
    this.ws = socket;

    socket.onmessage = (event) => {
      if (this.ws !== socket || this.closed || typeof event.data !== 'string') return;
      const raw = event.data;
      this.msgQueue = this.msgQueue.then(async () => {
        if (this.ws !== socket || this.closed) return;
        let msg: Record<string, unknown>;
        try {
          const parsed: unknown = JSON.parse(raw);
          if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
            throw new Error('Malformed signaling JSON');
          }
          msg = parsed as Record<string, unknown>;
        } catch {
          this.events.onError('INVALID_JSON', 'Invalid signaling message received');
          return;
        }
        await this.handleMessage(msg);
      });
    };

    socket.onerror = () => {
      if (this.ws !== socket || this.closed) return;
      this.rejectPendingClaim(new Error('Signaling WebSocket error'));
      this.events.onError('WS_ERROR', 'Unable to connect to signaling server');
    };

    socket.onclose = (ev) => {
      if (this.ws !== socket) return;
      this.ws = null;
      this.rejectPendingClaim(new Error('Signaling connection closed'));
      if (!this.closed) {
        this.events.onClose?.(ev.wasClean);
      }
    };
  }

  private rejectPendingClaim(err: Error): void {
    if (this.pendingClaim) {
      const p = this.pendingClaim;
      this.pendingClaim = null;
      p.reject(err);
    }
  }

  private sendJson(payload: Record<string, unknown>): void {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) {
      throw new Error('Signaling WebSocket is not open');
    }
    this.ws.send(JSON.stringify(payload));
  }

  private async handleMessage(msg: Record<string, unknown>): Promise<void> {
    const type = typeof msg.type === 'string' ? msg.type : '';
    switch (type) {
      case 'CHALLENGE': {
        const nonce = typeof msg.nonce === 'string' ? msg.nonce : '';
        if (!nonce) {
          this.events.onError('SIGNAL_ERROR', 'Invalid CHALLENGE from signaling server');
          return;
        }
        try {
          if (this.config.role === 'sender') {
            const proof = await computeSenderAuthProof(this.config.senderToken, nonce);
            if (this.closed) return;
            this.sendJson({
              type: 'AUTH_SENDER',
              sessionId: this.config.sessionId,
              proof,
            });
          } else if (
            this.config.mode === 'resume' &&
            (this.config.resumeTokenBytes || this.config.resumeAuthKeyBytes)
          ) {
            const proof = this.config.resumeTokenBytes
              ? await computeSignalingResumeProof(this.config.resumeTokenBytes, nonce)
              : await computeSignalingProofFromAuthKey(this.config.resumeAuthKeyBytes!, nonce);
            if (this.closed) return;
            this.sendJson({
              type: 'AUTH_RECEIVER',
              sessionId: this.config.sessionId,
              mode: 'resume',
              proof,
            });
          } else {
            const proof = await computeSignalingInitialProof(this.config.secretBytes, nonce);
            if (this.closed) return;
            this.sendJson({
              type: 'AUTH_RECEIVER',
              sessionId: this.config.sessionId,
              mode: 'initial',
              proof,
            });
          }
        } catch (err) {
          this.events.onError('AUTH_ERROR', err instanceof Error ? err.message : String(err));
        }
        break;
      }

      case 'AUTH_OK': {
        this.authenticated = true;
        const safeIce = sanitizeStunOnlyIceServers(msg.iceServers);
        this.events.onAuthOk({
          role: this.config.role,
          sessionId: typeof msg.sessionId === 'string' ? msg.sessionId : this.config.sessionId,
          state: typeof msg.state === 'string' ? msg.state : 'created',
          iceServers: safeIce,
          peerId: typeof msg.peerId === 'string' ? msg.peerId : undefined,
          senderOnline: typeof msg.senderOnline === 'boolean' ? msg.senderOnline : undefined,
        });
        break;
      }

      case 'PEER_JOINED':
      case 'PEER_CONNECTED': {
        this.events.onPeerJoined?.({
          mode: msg.mode === 'resume' ? 'resume' : 'initial',
          peerId: typeof msg.peerId === 'string' ? msg.peerId : undefined,
        });
        break;
      }

      case 'PEER_RESUMED': {
        this.events.onPeerJoined?.({
          mode: 'resume',
          peerId: typeof msg.peerId === 'string' ? msg.peerId : undefined,
        });
        break;
      }

      case 'PEER_DISCONNECTED': {
        this.events.onPeerDisconnected?.({
          state: typeof msg.state === 'string' ? msg.state : undefined,
          resumeExpiresAt: typeof msg.resumeExpiresAt === 'string' ? msg.resumeExpiresAt : null,
        });
        break;
      }

      case 'STATE_CHANGED': {
        this.events.onStateChanged?.({
          state: typeof msg.state === 'string' ? msg.state : '',
          resumeExpiresAt: typeof msg.resumeExpiresAt === 'string' ? msg.resumeExpiresAt : null,
        });
        break;
      }

      case 'OFFER': {
        if (typeof msg.sdp === 'string') {
          this.events.onOffer?.(msg.sdp);
        }
        break;
      }

      case 'ANSWER': {
        if (typeof msg.sdp === 'string') {
          this.events.onAnswer?.(msg.sdp);
        }
        break;
      }

      case 'ICE_CANDIDATE': {
        const rawCand = typeof msg.candidate === 'string' ? msg.candidate : '';
        const cleaned = rawCand.startsWith('a=') ? rawCand.slice(2) : rawCand;
        this.events.onIceCandidate?.({
          candidate: cleaned,
          sdpMid: typeof msg.sdpMid === 'string' ? msg.sdpMid : null,
          sdpMLineIndex: typeof msg.sdpMLineIndex === 'number' ? msg.sdpMLineIndex : null,
        });
        break;
      }

      case 'CLAIMED': {
        if (this.pendingClaim) {
          const p = this.pendingClaim;
          this.pendingClaim = null;
          p.resolve();
        }
        break;
      }

      case 'BYE': {
        this.events.onBye?.(typeof msg.reason === 'string' ? msg.reason : undefined);
        break;
      }

      case 'SESSION_REVOKED':
      case 'SESSION_EXPIRED':
      case 'SESSION_COMPLETED': {
        this.rejectPendingClaim(new Error(type));
        this.events.onSessionTerminal?.(type);
        break;
      }

      case 'ERROR': {
        const code = typeof msg.code === 'string' ? msg.code : 'SIGNAL_ERROR';
        const message = typeof msg.message === 'string' ? msg.message : code;
        if (this.pendingClaim) {
          this.rejectPendingClaim(new Error(`${code}: ${message}`));
        } else {
          this.events.onError(code, message);
        }
        break;
      }

      default:
        break;
    }
  }

  sendOffer(sdp: string): void {
    this.sendJson({ type: 'OFFER', sdp });
  }

  sendAnswer(sdp: string): void {
    this.sendJson({ type: 'ANSWER', sdp });
  }

  sendIceCandidate(candidate: RTCIceCandidate): void {
    if (!candidate.candidate || !this.ws || this.ws.readyState !== WebSocket.OPEN) return;
    this.sendJson({
      type: 'ICE_CANDIDATE',
      candidate: candidate.candidate,
      sdpMid: candidate.sdpMid ?? null,
      sdpMLineIndex: candidate.sdpMLineIndex ?? null,
    });
  }

  claim(resumeAuthKeyHex: string, peerId: string): Promise<void> {
    if (!this.authenticated) {
      return Promise.reject(new Error('Cannot CLAIM before authentication'));
    }
    return new Promise((resolve, reject) => {
      this.pendingClaim = { resolve, reject };
      try {
        this.sendJson({
          type: 'CLAIM',
          resumeAuthKey: resumeAuthKeyHex,
          peerId,
        });
      } catch (err) {
        this.pendingClaim = null;
        reject(err instanceof Error ? err : new Error(String(err)));
      }
    });
  }

  sendTransferStarted(): void {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      this.sendJson({ type: 'TRANSFER_STARTED' });
    }
  }

  sendTransferInterrupted(): void {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      this.sendJson({ type: 'TRANSFER_INTERRUPTED' });
    }
  }

  sendComplete(): void {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      this.sendJson({ type: 'COMPLETE' });
    }
  }

  sendAuthRejected(): void {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      this.sendJson({ type: 'AUTH_REJECTED' });
    }
  }

  sendBye(reason = 'CLIENT_CLOSED'): void {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      try {
        this.sendJson({ type: 'BYE', reason: reason.slice(0, 120) });
      } catch {
        // ignore best-effort bye
      }
    }
  }

  close(): void {
    this.closed = true;
    this.rejectPendingClaim(new Error('Signaling client closed'));
    if (this.ws) {
      const s = this.ws;
      this.ws = null;
      s.onmessage = null;
      s.onerror = null;
      s.onclose = null;
      try {
        s.close();
      } catch {
        // ignore
      }
    }
  }
}
