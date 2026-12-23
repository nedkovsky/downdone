/**
 * DownDone-P2P-v1 WebRTC Sender & Receiver sessions backed by Tauri Rust disk IPC.
 * Strictly STUN-only (zero TURN relays), mutual E2EE handshake, AES-256-GCM framing,
 * credit-window flow control, and per-file SHA-256 integrity verification.
 */

import { api } from '../api/tauri';
import type { P2pConnectivitySettings, P2pManifest, P2pResumeCheckpoint } from '../types/ipc';
import { DEFAULT_P2P_CONNECTIVITY_SETTINGS } from '../types/ipc';
import {
  DATA_CHANNEL_LABEL,
  DEFAULT_SIGNALING_ORIGIN,
  INNER_CHUNK,
  INNER_CREDIT_UPDATE,
  INNER_ERROR_ABORT,
  INNER_FILE_COMPLETE,
  INNER_MANIFEST,
  INNER_RANGE_ACK,
  INNER_REQUEST_RANGE,
  INNER_REQUEST_THUMBNAIL,
  INNER_SELECT_ACK,
  INNER_SELECT_FILES,
  INNER_TRANSFER_COMPLETE_ACK,
  MAX_THUMBNAIL_BYTES,
  MODE_INITIAL,
  MODE_RESUME,
  MSG_HELLO_RECEIVER,
  MSG_HELLO_SENDER,
  SessionCipher,
  base64UrlDecode,
  base64UrlEncode,
  buildEffectiveIceServers,
  bytesToHex,
  computeAuthMessage,
  computeTranscriptHash,
  decodeChunkInner,
  decodeHello,
  decodeJsonInner,
  deriveHandshakeKeys,
  deriveResumeAuthKey,
  encodeChunkInner,
  encodeHello,
  encodeJsonInner,
  encodeThumbnailDataInner,
  extractDtlsFingerprint,
  generateEphemeralKeyPair,
  hexToBytes,
  isTcpIceCandidate,
  randomBytes,
  validateManifest,
  validateStunOnlyIceServers,
  verifyAuthMessage,
  zeroize,
} from './crypto';
import type { EphemeralKeyPair, StunIceServer, ValidatedWireManifest } from './crypto';
import { SignalingClient, createSignalingSession, revokeSignalingSession } from './signaling';

const SENDER_CHUNK_SIZE = 65_536; // 64 KiB safe WebRTC DataChannel payload
const SENDER_BUFFERED_HIGH = 2 * 1024 * 1024; // 2 MiB DataChannel buffer ceiling
const SENDER_BUFFERED_LOW = 512 * 1024; // 512 KiB resume threshold
const RECEIVER_CREDIT_WINDOW = 4 * 1024 * 1024; // 4 MiB credit window
const RECEIVER_CREDIT_GRANT_THRESHOLD = 1024 * 1024; // Grant every 1 MiB flushed
const CONNECT_TIMEOUT_MS = 30_000;
const PROGRESS_INTERVAL_MS = 150;
const CHECKPOINT_SAVE_INTERVAL_MS = 2_000;
const CHECKPOINT_SAVE_BYTE_THRESHOLD = 512 * 1024;
const P2P_LOCAL_RESUME_RETENTION_SECS = 30 * 24 * 3600;
const HEX_64_RE = /^[0-9a-fA-F]{64}$/;
const THUMBNAIL_EXTENSIONS = new Set(['jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp', 'ico', 'avif']);

function isThumbnailImagePath(relPath: string): boolean {
  const dot = relPath.lastIndexOf('.');
  if (dot < 0 || dot === relPath.length - 1) return false;
  return THUMBNAIL_EXTENSIONS.has(relPath.slice(dot + 1).toLowerCase());
}

function thumbnailMimeHint(relPath: string): string {
  const dot = relPath.lastIndexOf('.');
  const ext = dot >= 0 ? relPath.slice(dot + 1).toLowerCase() : '';
  switch (ext) {
    case 'png':
      return 'image/png';
    case 'webp':
      return 'image/webp';
    case 'gif':
      return 'image/gif';
    case 'bmp':
      return 'image/bmp';
    case 'avif':
      return 'image/avif';
    default:
      return 'image/jpeg';
  }
}

async function generateJpegThumbnail(
  base64Data: string,
  mimeHint: string,
  requestedMaxSide: number,
): Promise<Uint8Array | null> {
  if (typeof createImageBitmap !== 'function') return null;
  const raw = base64ToBytes(base64Data);
  const blob = new Blob([raw], { type: mimeHint });
  const bitmap = await createImageBitmap(blob, { imageOrientation: 'from-image' });
  try {
    const srcW = bitmap.width;
    const srcH = bitmap.height;
    if (srcW <= 0 || srcH <= 0) return null;

    const clamped = Math.max(64, Math.min(320, Math.round(requestedMaxSide || 240)));
    const sideCandidates = Array.from(new Set([clamped, Math.min(clamped, 160), 96])).sort((a, b) => b - a);
    const qualities = [0.72, 0.55, 0.38];

    for (const side of sideCandidates) {
      const scale = Math.min(1, side / Math.max(srcW, srcH));
      const dstW = Math.max(1, Math.round(srcW * scale));
      const dstH = Math.max(1, Math.round(srcH * scale));

      let canvas: OffscreenCanvas | HTMLCanvasElement;
      if (typeof OffscreenCanvas !== 'undefined') {
        canvas = new OffscreenCanvas(dstW, dstH);
      } else if (typeof document !== 'undefined') {
        const el = document.createElement('canvas');
        el.width = dstW;
        el.height = dstH;
        canvas = el;
      } else {
        return null;
      }

      const ctx = canvas.getContext('2d') as OffscreenCanvasRenderingContext2D | CanvasRenderingContext2D | null;
      if (!ctx) return null;
      ctx.drawImage(bitmap, 0, 0, dstW, dstH);

      for (const quality of qualities) {
        let encodedBlob: Blob | null = null;
        if ('convertToBlob' in canvas && typeof canvas.convertToBlob === 'function') {
          encodedBlob = await canvas.convertToBlob({ type: 'image/jpeg', quality });
        } else if ('toBlob' in canvas && typeof canvas.toBlob === 'function') {
          encodedBlob = await new Promise<Blob | null>((resolve) =>
            (canvas as HTMLCanvasElement).toBlob((b) => resolve(b), 'image/jpeg', quality),
          );
        }
        if (!encodedBlob) continue;
        if (encodedBlob.size > 0 && encodedBlob.size <= MAX_THUMBNAIL_BYTES) {
          return new Uint8Array(await encodedBlob.arrayBuffer());
        }
      }
    }
    return null;
  } finally {
    bitmap.close();
  }
}

export type P2pSessionStatus =
  | 'idle'
  | 'preparing'
  | 'waiting'
  | 'connecting'
  | 'handshaking'
  | 'transferring'
  | 'verifying'
  | 'completed'
  | 'cancelled'
  | 'failed';

export interface P2pSessionSnapshot {
  role: 'sender' | 'receiver';
  status: P2pSessionStatus;
  shareUrl: string | null;
  sessionId: string | null;
  shareName: string;
  fileCount: number;
  bytesTransferred: number;
  totalBytes: number;
  speedBytesPerSec: number | null;
  currentFile: string;
  error: string | null;
  isConnectivityError?: boolean;
  resumeExpiresAt?: string | null;
  canExtendResume?: boolean;
  isUnlimited?: boolean;
  publishedPath: string | null;
  jobId: string | null;
  isResuming?: boolean;
}

type SnapshotListener = (snapshot: P2pSessionSnapshot) => void;

function isTerminal(status: P2pSessionStatus): boolean {
  return status === 'completed' || status === 'cancelled' || status === 'failed';
}

function base64ToBytes(b64: string): Uint8Array<ArrayBuffer> {
  const bin = atob(b64);
  const out = new Uint8Array(new ArrayBuffer(bin.length));
  for (let i = 0; i < bin.length; i += 1) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

function bytesToBase64(bytes: Uint8Array): string {
  const CHUNK = 0x8000;
  let bin = '';
  for (let i = 0; i < bytes.byteLength; i += CHUNK) {
    const slice = bytes.subarray(i, Math.min(i + CHUNK, bytes.byteLength));
    bin += String.fromCharCode(...slice);
  }
  return btoa(bin);
}

// ============================================================================
// P2pSenderSession
// ============================================================================

export class P2pSenderSession {
  private readonly origin: string;
  private readonly onUpdate: SnapshotListener;

  private snapshot: P2pSessionSnapshot = {
    role: 'sender',
    status: 'idle',
    shareUrl: null,
    sessionId: null,
    shareName: '',
    fileCount: 0,
    bytesTransferred: 0,
    totalBytes: 0,
    speedBytesPerSec: null,
    currentFile: '',
    error: null,
    isConnectivityError: false,
    resumeExpiresAt: null,
    canExtendResume: false,
    isUnlimited: false,
    publishedPath: null,
    jobId: null,
  };

  private sendId: string | null = null;
  private manifest: P2pManifest | null = null;
  private sessionId: string | null = null;
  private sessionIdBytes: Uint8Array | null = null;
  private senderToken: string | null = null;
  private secretBytes: Uint8Array | null = null;
  private resumeTokenBytes: Uint8Array | null = null;
  private activePeerId: string | null = null;
  private currentMode: number = MODE_INITIAL;
  private claimed = false;
  private claimingInitialSession = false;

  private signaling: SignalingClient | null = null;
  private pc: RTCPeerConnection | null = null;
  private dc: RTCDataChannel | null = null;
  private iceServers: StunIceServer[] = [];
  private pendingIce: RTCIceCandidateInit[] = [];
  private connectTimer: ReturnType<typeof setTimeout> | null = null;
  private isUnlimited = false;

  private phase: 'idle' | 'wait_hello' | 'wait_auth' | 'ready' | 'streaming' | 'done' = 'idle';
  private localFp: string | null = null;
  private remoteFp: string | null = null;
  private ephemeral: EphemeralKeyPair | null = null;
  private nonceS: Uint8Array | null = null;
  private transcriptHash: Uint8Array | null = null;
  private authKey: CryptoKey | null = null;
  private cipher: SessionCipher | null = null;

  private dcQueue: Promise<void> = Promise.resolve();
  private sendQueue: Promise<void> = Promise.resolve();
  private availableCredit = 0;
  private creditWaiters: Array<() => void> = [];
  private bufferWaiters: Array<() => void> = [];
  private streamingAbort = false;
  private bytesSentByFile = new Map<number, number>();
  // Completion of one file is scoped to a channel. Hashes for the final
  // transfer acknowledgement must survive a reconnect, unlike this set.
  private completedOnChannel = new Set<number>();
  private verifiedSentHashes = new Map<number, string>();
  private selectedFileIds: Set<number> | null = null;
  private transferStartMs = 0;
  private lastProgressEmitMs = 0;

  private readonly p2pApi: typeof api;
  private readonly connectivity: P2pConnectivitySettings;

  constructor(
    onUpdate: SnapshotListener,
    origin: string = DEFAULT_SIGNALING_ORIGIN,
    deps?: { api?: typeof api; connectivity?: P2pConnectivitySettings },
  ) {
    this.onUpdate = onUpdate;
    this.origin = origin;
    this.p2pApi = deps?.api ?? api;
    this.connectivity = deps?.connectivity ?? DEFAULT_P2P_CONNECTIVITY_SETTINGS;
  }

  getSnapshot(): P2pSessionSnapshot {
    return { ...this.snapshot };
  }

  private emit(patch: Partial<P2pSessionSnapshot>): void {
    this.snapshot = { ...this.snapshot, ...patch };
    this.onUpdate(this.getSnapshot());
  }

  async start(paths: string[], durationHours: number | null = null): Promise<void> {
    if (!paths.length) {
      throw new Error('Select at least one file or folder to share');
    }
    this.emit({
      status: 'preparing',
      error: null,
      bytesTransferred: 0,
      speedBytesPerSec: null,
      isUnlimited: false,
    });

    try {
      const prepared = await this.p2pApi.p2pPrepareSend(paths);
      this.sendId = prepared.sendId;
      this.manifest = prepared.manifest;

      this.secretBytes = randomBytes(32);
      this.resumeTokenBytes = randomBytes(32);
      const secretStr = base64UrlEncode(this.secretBytes);

      const created = await createSignalingSession(this.secretBytes, this.origin, durationHours);
      this.sessionId = created.sessionId;
      this.sessionIdBytes = base64UrlDecode(created.sessionId);
      this.senderToken = created.senderToken;
      this.isUnlimited = created.unlimited;

      const shareUrl = `${this.origin}/s/${created.sessionId}#${secretStr}`;
      this.emit({
        status: 'waiting',
        shareUrl,
        sessionId: created.sessionId,
        shareName: prepared.manifest.rootName,
        fileCount: prepared.manifest.files.length,
        totalBytes: prepared.manifest.totalBytes,
        isUnlimited: created.unlimited,
      });

      this.signaling = new SignalingClient(
        {
          role: 'sender',
          origin: this.origin,
          sessionId: created.sessionId,
          senderToken: created.senderToken,
        },
        {
          onAuthOk: ({ iceServers }) => {
            this.iceServers = buildEffectiveIceServers(
              iceServers,
              this.connectivity.enableExtraStunServers,
            );
          },
          onPeerJoined: ({ mode, peerId }) => {
            if (isTerminal(this.snapshot.status)) return;
            this.activePeerId = peerId ?? null;
            this.currentMode = mode === 'resume' ? MODE_RESUME : MODE_INITIAL;
            void this.beginPeerConnection();
          },
          onAnswer: (sdp) => {
            void this.handleAnswer(sdp);
          },
          onIceCandidate: (init) => {
            void this.handleRemoteIce(init);
          },
          onPeerDisconnected: (payload) => {
            if (!isTerminal(this.snapshot.status) && (!this.dc || this.dc.readyState !== 'open')) {
              this.resetPeerConnectionOnly();
              const isInterrupted = this.claimed || payload?.state === 'interrupted';
              const resumeExp = payload?.resumeExpiresAt ?? null;
              this.emit({
                status: 'waiting',
                speedBytesPerSec: null,
                error: null,
                ...(isInterrupted
                  ? this.isUnlimited && !resumeExp
                    ? {
                        canExtendResume: false,
                        resumeExpiresAt: null,
                        isUnlimited: true,
                      }
                    : {
                        canExtendResume: true,
                        resumeExpiresAt: resumeExp,
                      }
                  : {}),
              });
            }
          },
          onStateChanged: ({ state, resumeExpiresAt }) => {
            if (!isTerminal(this.snapshot.status) && state === 'interrupted') {
              if (this.isUnlimited && !resumeExpiresAt) {
                this.emit({
                  canExtendResume: false,
                  resumeExpiresAt: null,
                  isUnlimited: true,
                });
              } else {
                this.emit({
                  canExtendResume: true,
                  resumeExpiresAt: resumeExpiresAt ?? null,
                });
              }
            }
          },
          onBye: (reason) => {
            if (!isTerminal(this.snapshot.status)) {
              if (reason === 'RECEIVER_CANCELLED') {
                void this.fail('Receiver cancelled the transfer');
              } else if (this.claimed && this.signaling) {
                this.resetPeerConnectionOnly();
                this.emit({
                  status: 'waiting',
                  speedBytesPerSec: null,
                  error: null,
                  canExtendResume: true,
                });
              } else {
                void this.fail('Peer disconnected');
              }
            }
          },
          onSessionTerminal: (ev) => {
            if (!isTerminal(this.snapshot.status)) {
              void this.fail(`Session ended (${ev})`);
            }
          },
          onError: (_code, message) => {
            if (!isTerminal(this.snapshot.status)) {
              void this.fail(message);
            }
          },
          onClose: () => {
            if (!isTerminal(this.snapshot.status) && (!this.dc || this.dc.readyState !== 'open')) {
              void this.fail('Signaling connection closed');
            }
          },
        },
      );

      this.signaling.connect();
    } catch (err) {
      await this.fail(err instanceof Error ? err.message : String(err));
    }
  }

  private async beginPeerConnection(): Promise<void> {
    this.resetPeerConnectionOnly();
    this.emit({ status: 'connecting', error: null, isConnectivityError: false });

    try {
      const validatedIce = validateStunOnlyIceServers(this.iceServers);
      const pc = new RTCPeerConnection({ iceServers: validatedIce });
      this.pc = pc;

      pc.onicecandidate = (ev) => {
        if (ev.candidate && this.signaling) {
          if (!this.connectivity.enableIceTcp && isTcpIceCandidate(ev.candidate.candidate)) {
            return;
          }
          this.signaling.sendIceCandidate(ev.candidate);
        }
      };

      pc.oniceconnectionstatechange = () => {
        if (this.pc !== pc || isTerminal(this.snapshot.status)) return;
        if (pc.iceConnectionState === 'failed') {
          if (this.claimed && this.signaling) {
            this.resetPeerConnectionOnly();
            this.emit({
              status: 'waiting',
              speedBytesPerSec: null,
              error: 'Direct P2P connection failed (strict NAT or firewall). Files are never relayed.',
              isConnectivityError: true,
            });
          } else {
            void this.fail(
              'Direct P2P connection failed (strict NAT or firewall). Files are never relayed.',
              true,
            );
          }
        }
      };

      this.connectTimer = setTimeout(() => {
        this.connectTimer = null;
        if (!isTerminal(this.snapshot.status) && (!this.dc || this.dc.readyState !== 'open')) {
          if (this.claimed && this.signaling) {
            this.resetPeerConnectionOnly();
            this.emit({
              status: 'waiting',
              speedBytesPerSec: null,
              error: 'Direct P2P connection failed (strict NAT or firewall). Files are never relayed.',
              isConnectivityError: true,
            });
          } else {
            void this.fail(
              'Direct P2P connection failed (strict NAT or firewall). Files are never relayed.',
              true,
            );
          }
        }
      }, CONNECT_TIMEOUT_MS);

      const dc = pc.createDataChannel(DATA_CHANNEL_LABEL, { ordered: true });
      this.dc = dc;
      dc.binaryType = 'arraybuffer';
      dc.bufferedAmountLowThreshold = SENDER_BUFFERED_LOW;

      dc.onbufferedamountlow = () => {
        const waiters = this.bufferWaiters;
        this.bufferWaiters = [];
        for (const w of waiters) w();
      };

      dc.onopen = () => {
        if (this.dc !== dc || isTerminal(this.snapshot.status)) return;
        void this.onDataChannelOpen();
      };

      dc.onmessage = (event) => {
        if (this.dc !== dc || isTerminal(this.snapshot.status)) return;
        this.dcQueue = this.dcQueue.then(() =>
          this.handleDataChannelMessage(event.data).catch((err) => {
            void this.abortAndFail('PROTOCOL_ERROR', err instanceof Error ? err.message : String(err));
          }),
        );
      };

      dc.onclose = () => {
        if (this.dc !== dc || isTerminal(this.snapshot.status)) return;
        if (this.claimed && this.signaling && this.phase !== 'done') {
          this.resetPeerConnectionOnly();
          this.emit({ status: 'waiting', speedBytesPerSec: null, error: null });
        } else {
          void this.fail('DataChannel closed before transfer completed');
        }
      };

      dc.onerror = () => {
        if (this.dc !== dc || isTerminal(this.snapshot.status)) return;
        void this.fail('WebRTC DataChannel error');
      };

      const offer = await pc.createOffer();
      await pc.setLocalDescription(offer);
      const localSdp = pc.localDescription?.sdp || offer.sdp;
      if (!localSdp) throw new Error('Missing local offer SDP');
      this.localFp = extractDtlsFingerprint(localSdp);
      this.signaling?.sendOffer(localSdp);
    } catch (err) {
      await this.fail(err instanceof Error ? err.message : String(err));
    }
  }

  private async handleAnswer(sdp: string): Promise<void> {
    if (!this.pc || isTerminal(this.snapshot.status)) return;
    try {
      this.remoteFp = extractDtlsFingerprint(sdp);
      await this.pc.setRemoteDescription({ type: 'answer', sdp });
      const queued = this.pendingIce;
      this.pendingIce = [];
      for (const c of queued) {
        await this.pc.addIceCandidate(c);
      }
    } catch (err) {
      await this.fail(err instanceof Error ? err.message : String(err));
    }
  }

  private async handleRemoteIce(init: RTCIceCandidateInit): Promise<void> {
    if (!this.connectivity.enableIceTcp && isTcpIceCandidate(init.candidate)) {
      return;
    }
    if (!this.pc || !this.pc.remoteDescription) {
      this.pendingIce.push(init);
      return;
    }
    try {
      await this.pc.addIceCandidate(init);
    } catch {
      // ignore late/invalid ICE candidates
    }
  }

  private async onDataChannelOpen(): Promise<void> {
    if (this.connectTimer) {
      clearTimeout(this.connectTimer);
      this.connectTimer = null;
    }
    if (!this.dc || this.dc.readyState !== 'open') return;
    this.emit({ status: 'handshaking', isConnectivityError: false });
    this.phase = 'wait_hello';

    try {
      this.ephemeral = await generateEphemeralKeyPair();
      this.nonceS = randomBytes(32);
      const hello = encodeHello({
        type: MSG_HELLO_SENDER,
        mode: this.currentMode,
        publicKeyBytes: this.ephemeral.publicKeyBytes,
        nonce: this.nonceS,
      });
      this.dc.send(hello);
    } catch (err) {
      await this.fail(err instanceof Error ? err.message : String(err));
    }
  }

  private sendEncrypted(inner: Uint8Array): Promise<void> {
    const run = this.sendQueue.then(async () => {
      if (!this.cipher || !this.dc || this.dc.readyState !== 'open') {
        throw new Error('Encrypted DataChannel is not open');
      }
      const frame = await this.cipher.encrypt(inner);
      if (!this.dc || this.dc.readyState !== 'open') {
        throw new Error('DataChannel closed before send');
      }
      this.dc.send(frame);
    });
    this.sendQueue = run.catch(() => {});
    return run;
  }

  private async handleDataChannelMessage(rawData: unknown): Promise<void> {
    if (isTerminal(this.snapshot.status)) return;

    let bytes: Uint8Array;
    if (rawData instanceof ArrayBuffer) {
      bytes = new Uint8Array(rawData);
    } else if (rawData instanceof Blob) {
      bytes = new Uint8Array(await rawData.arrayBuffer());
    } else {
      throw new Error('Expected binary DataChannel frame');
    }

    if (this.phase === 'wait_hello') {
      const hello = decodeHello(bytes, MSG_HELLO_RECEIVER);
      if (hello.mode !== this.currentMode) {
        throw new Error('Unsupported or mismatched handshake mode');
      }
      if (!this.sessionIdBytes || !this.secretBytes || !this.localFp || !this.remoteFp || !this.ephemeral || !this.nonceS) {
        throw new Error('Handshake state not initialized');
      }
      this.transcriptHash = await computeTranscriptHash({
        sessionIdBytes: this.sessionIdBytes,
        mode: this.currentMode,
        fpSender: this.localFp,
        fpReceiver: this.remoteFp,
        pubSender: this.ephemeral.publicKeyBytes,
        pubReceiver: hello.publicKeyBytes,
        nonceSender: this.nonceS,
        nonceReceiver: hello.nonce,
      });
      const derived = await deriveHandshakeKeys({
        mode: this.currentMode,
        sessionIdBytes: this.sessionIdBytes,
        secretBytes: this.secretBytes,
        resumeTokenBytes: this.currentMode === MODE_RESUME ? this.resumeTokenBytes : null,
        localPrivateKey: this.ephemeral.privateKey,
        remotePublicKeyBytes: hello.publicKeyBytes,
        transcriptHash: this.transcriptHash,
      });
      this.authKey = derived.authKey;
      this.cipher = new SessionCipher({
        sessionKey: derived.sessionKey,
        sessionIdBytes: this.sessionIdBytes,
        localRole: 'sender',
        epoch: 0,
      });
      this.ephemeral = null;
      this.phase = 'wait_auth';
      return;
    }

    if (this.phase === 'wait_auth') {
      if (!this.authKey || !this.transcriptHash || !this.cipher || !this.manifest || !this.resumeTokenBytes) {
        throw new Error('Missing auth state');
      }
      const ok = await verifyAuthMessage(this.authKey, this.transcriptHash, 'receiver', bytes);
      const authKey = this.authKey;
      this.authKey = null;
      if (!ok) {
        this.signaling?.sendAuthRejected();
        await this.fail('Receiver failed encryption key verification');
        return;
      }

      const authSender = await computeAuthMessage(authKey, this.transcriptHash, 'sender');
      if (!this.dc || this.dc.readyState !== 'open') return;
      this.completedOnChannel.clear();
      this.dc.send(authSender);

      const wireManifest: Record<string, unknown> = {
        version: 1,
        shareName: this.manifest.rootName,
        totalSize: this.manifest.totalBytes,
        isMultiFile: this.manifest.isDirectory,
        supportsSelection: true,
        supportsThumbnails: true,
        files: this.manifest.files.map((f) => ({
          id: f.id,
          relPath: f.relativePath,
          size: f.sizeBytes,
          ...(isThumbnailImagePath(f.relativePath) ? { hasThumb: true } : {}),
        })),
      };
      if (this.currentMode === MODE_INITIAL) {
        wireManifest.resumeToken = bytesToHex(this.resumeTokenBytes);
      }
      // Defer signaling CLAIM + TRANSFER_STARTED until the receiver proves it has
      // durably persisted MANIFEST + resumeToken by sending REQUEST_RANGE or TRANSFER_COMPLETE_ACK.
      await this.sendEncrypted(encodeJsonInner(INNER_MANIFEST, wireManifest));
      this.phase = 'ready';
      this.transferStartMs = performance.now();
      this.emit({
        status: 'transferring',
        isResuming: this.currentMode === MODE_RESUME,
        canExtendResume: false,
        resumeExpiresAt: null,
      });
      return;
    }

    if (!this.cipher) throw new Error('Missing session cipher');
    const pt = await this.cipher.decrypt(bytes);
    if (pt.byteLength < 1) throw new Error('Empty encrypted inner frame');
    const innerType = pt[0];

    if (innerType === INNER_ERROR_ABORT) {
      let reason = 'Receiver aborted the transfer';
      try {
        const obj = decodeJsonInner(pt, INNER_ERROR_ABORT);
        if (typeof obj.message === 'string' && obj.message.length > 0) {
          reason = obj.message;
        }
      } catch {
        // ignore
      }
      await this.fail(reason);
      return;
    }

    if (innerType === INNER_CREDIT_UPDATE) {
      const upd = decodeJsonInner<{ fileId: number; grantBytes: number }>(pt, INNER_CREDIT_UPDATE);
      if (typeof upd.grantBytes !== 'number' || upd.grantBytes <= 0) {
        throw new Error('Invalid CREDIT_UPDATE');
      }
      this.availableCredit += upd.grantBytes;
      const waiters = this.creditWaiters;
      this.creditWaiters = [];
      for (const w of waiters) w();
      return;
    }

    if (innerType === INNER_SELECT_FILES) {
      if (this.phase !== 'ready') {
        throw new Error('Unexpected SELECT_FILES while streaming');
      }
      const req = decodeJsonInner<{ fileIds: unknown }>(pt, INNER_SELECT_FILES);
      await this.handleSelectFiles(req);
      return;
    }

    if (innerType === INNER_REQUEST_THUMBNAIL) {
      if (this.phase !== 'ready') {
        throw new Error('Unexpected REQUEST_THUMBNAIL while streaming');
      }
      const req = decodeJsonInner<{ fileId: number; maxSide?: number }>(pt, INNER_REQUEST_THUMBNAIL);
      await this.handleRequestThumbnail(req);
      return;
    }

    if (innerType === INNER_REQUEST_RANGE) {
      if (this.phase !== 'ready') {
        throw new Error('Unexpected REQUEST_RANGE while streaming');
      }
      const req = decodeJsonInner<{
        fileId: number;
        offset: number;
        creditBytes: number;
        tailHash?: string | null;
      }>(pt, INNER_REQUEST_RANGE);
      await this.handleRequestRange(req);
      return;
    }

    if (innerType === INNER_TRANSFER_COMPLETE_ACK) {
      if (this.phase !== 'ready') {
        throw new Error('Unexpected TRANSFER_COMPLETE_ACK');
      }
      const ack = decodeJsonInner<{
        mode: string;
        verifiedFiles: Array<{ fileId: number; size: number; sha256: string }>;
      }>(pt, INNER_TRANSFER_COMPLETE_ACK);
      this.validateTransferCompleteAck(ack);
      await this.ensureInitialSessionClaimed();
      this.phase = 'done';
      this.signaling?.sendComplete();
      this.emit({
        status: 'completed',
        bytesTransferred: this.effectiveTotalBytes(),
        speedBytesPerSec: null,
      });
      await this.cleanup(false);
      return;
    }

    throw new Error(`Unexpected inner message 0x${innerType.toString(16)}`);
  }

  private async ensureInitialSessionClaimed(): Promise<void> {
    if (
      this.currentMode !== MODE_INITIAL ||
      this.claimed ||
      this.claimingInitialSession ||
      !this.signaling ||
      !this.activePeerId ||
      !this.resumeTokenBytes
    ) {
      return;
    }
    this.claimingInitialSession = true;
    try {
      const resumeAuthKey = await deriveResumeAuthKey(this.resumeTokenBytes);
      const resumeAuthKeyHex = bytesToHex(resumeAuthKey);
      zeroize(resumeAuthKey);
      await this.signaling.claim(resumeAuthKeyHex, this.activePeerId);
      this.claimed = true;
      this.signaling.sendTransferStarted();
    } finally {
      this.claimingInitialSession = false;
    }
  }

  private effectiveTargetFiles() {
    if (!this.manifest) return [];
    if (!this.selectedFileIds) return this.manifest.files;
    return this.manifest.files.filter((f) => this.selectedFileIds!.has(f.id));
  }

  private effectiveTotalBytes(): number {
    return this.effectiveTargetFiles().reduce((sum, f) => sum + f.sizeBytes, 0);
  }

  private async handleSelectFiles(req: { fileIds: unknown }): Promise<void> {
    if (!this.manifest) throw new Error('Missing send manifest');
    if (!Array.isArray(req.fileIds) || req.fileIds.length === 0) {
      await this.sendEncrypted(
        encodeJsonInner(INNER_SELECT_ACK, {
          ok: false,
          selectedCount: 0,
          totalSize: 0,
          reason: 'Select at least one file.',
        }),
      );
      return;
    }

    const byId = new Map(this.manifest.files.map((f) => [f.id, f]));
    const uniqueIds = new Set<number>();
    let totalBytes = 0;
    for (const rawId of req.fileIds) {
      if (typeof rawId !== 'number' || !Number.isInteger(rawId) || uniqueIds.has(rawId)) {
        await this.sendEncrypted(
          encodeJsonInner(INNER_SELECT_ACK, {
            ok: false,
            selectedCount: 0,
            totalSize: 0,
            reason: 'Invalid or duplicate fileId in selection.',
          }),
        );
        return;
      }
      const entry = byId.get(rawId);
      if (!entry) {
        await this.sendEncrypted(
          encodeJsonInner(INNER_SELECT_ACK, {
            ok: false,
            selectedCount: 0,
            totalSize: 0,
            reason: 'Unknown fileId in selection.',
          }),
        );
        return;
      }
      uniqueIds.add(rawId);
      totalBytes += entry.sizeBytes;
      if (!Number.isSafeInteger(totalBytes)) {
        await this.sendEncrypted(
          encodeJsonInner(INNER_SELECT_ACK, {
            ok: false,
            selectedCount: 0,
            totalSize: 0,
            reason: 'Selection size overflow.',
          }),
        );
        return;
      }
    }

    if (this.selectedFileIds !== null) {
      const same =
        this.selectedFileIds.size === uniqueIds.size &&
        Array.from(uniqueIds).every((id) => this.selectedFileIds!.has(id));
      if (!same) {
        await this.sendEncrypted(
          encodeJsonInner(INNER_SELECT_ACK, {
            ok: false,
            selectedCount: this.selectedFileIds.size,
            totalSize: this.effectiveTotalBytes(),
            reason: 'File selection is already locked for this session.',
          }),
        );
        return;
      }
    } else if (this.claimed) {
      await this.sendEncrypted(
        encodeJsonInner(INNER_SELECT_ACK, {
          ok: false,
          selectedCount: this.manifest.files.length,
          totalSize: this.manifest.totalBytes,
          reason: 'File selection cannot be changed after transfer starts.',
        }),
      );
      return;
    } else {
      this.selectedFileIds = uniqueIds;
      this.emit({ fileCount: uniqueIds.size, totalBytes });
      this.reportProgress(true);
    }

    await this.sendEncrypted(
      encodeJsonInner(INNER_SELECT_ACK, {
        ok: true,
        selectedCount: uniqueIds.size,
        totalSize: totalBytes,
      }),
    );
  }

  private async handleRequestThumbnail(req: { fileId: number; maxSide?: number }): Promise<void> {
    if (!this.manifest || !this.sendId) throw new Error('Missing send manifest');
    const file = this.manifest.files.find((f) => f.id === req.fileId);
    let jpegBytes: Uint8Array | null = null;
    if (file && isThumbnailImagePath(file.relativePath)) {
      try {
        const rawB64 = await this.p2pApi.p2pReadImageForThumbnail(this.sendId, file.id);
        if (rawB64) {
          jpegBytes = await generateJpegThumbnail(
            rawB64,
            thumbnailMimeHint(file.relativePath),
            typeof req.maxSide === 'number' ? req.maxSide : 240,
          );
        }
      } catch {
        jpegBytes = null;
      }
    }

    if (!this.cipher || !this.dc || this.dc.readyState !== 'open' || isTerminal(this.snapshot.status)) {
      return;
    }
    await this.sendEncrypted(
      encodeThumbnailDataInner({
        fileId: req.fileId,
        ok: jpegBytes !== null,
        mimeType: 'image/jpeg',
        data: jpegBytes ?? new Uint8Array(0),
      }),
    );
  }

  private validateTransferCompleteAck(ack: {
    mode: string;
    verifiedFiles: Array<{ fileId: number; size: number; sha256: string }>;
  }): void {
    if (ack.mode !== 'disk_saved' && ack.mode !== 'opfs_verified') {
      throw new Error(`Invalid TRANSFER_COMPLETE_ACK mode: ${ack.mode}`);
    }
    const targetFiles = this.effectiveTargetFiles();
    if (!Array.isArray(ack.verifiedFiles) || ack.verifiedFiles.length !== targetFiles.length) {
      throw new Error('Verified file count does not match selected files');
    }
    const byId = new Map<number, { fileId: number; size: number; sha256: string }>();
    for (const vf of ack.verifiedFiles) {
      if (vf && typeof vf.fileId === 'number') {
        byId.set(vf.fileId, vf);
      }
    }
    for (const file of targetFiles) {
      const vf = byId.get(file.id);
      if (!vf || vf.size !== file.sizeBytes || typeof vf.sha256 !== 'string' || !HEX_64_RE.test(vf.sha256)) {
        throw new Error(`Verified file mismatch for id=${file.id}`);
      }
      const expectedHash = this.verifiedSentHashes.get(file.id);
      if (!expectedHash) {
        throw new Error(`Premature TRANSFER_COMPLETE_ACK: file id=${file.id} not transferred`);
      }
      if (vf.sha256.toLowerCase() !== expectedHash.toLowerCase()) {
        throw new Error(`SHA-256 mismatch for ${file.relativePath}`);
      }
    }
  }

  private async handleRequestRange(req: {
    fileId: number;
    offset: number;
    creditBytes: number;
    tailHash?: string | null;
  }): Promise<void> {
    if (!this.manifest || !this.sendId) throw new Error('Missing send manifest');
    const alreadySent = this.completedOnChannel.has(req.fileId);
    if (alreadySent || (this.selectedFileIds !== null && !this.selectedFileIds.has(req.fileId))) {
      await this.sendEncrypted(
        encodeJsonInner(INNER_RANGE_ACK, {
          fileId: req.fileId,
          ok: false,
          reason: alreadySent ? 'File already sent on this channel' : 'Requested file is not in selected subset',
          acceptedOffset: 0,
          chunkSize: SENDER_CHUNK_SIZE,
        }),
      );
      return;
    }
    await this.ensureInitialSessionClaimed();
    const file = this.manifest.files.find((f) => f.id === req.fileId);
    if (!file || !Number.isSafeInteger(req.offset) || req.offset < 0 || req.offset > file.sizeBytes || req.creditBytes <= 0) {
      await this.sendEncrypted(
        encodeJsonInner(INNER_RANGE_ACK, {
          fileId: req.fileId,
          ok: false,
          reason: 'Invalid fileId, offset, or creditBytes',
          acceptedOffset: 0,
          chunkSize: SENDER_CHUNK_SIZE,
        }),
      );
      return;
    }

    let acceptedOffset = 0;
    if (req.offset > 0) {
      const expectedTailHash = typeof req.tailHash === 'string' ? req.tailHash.trim() : '';
      if (expectedTailHash.length > 0) {
        try {
          const matches = await this.p2pApi.p2pVerifySenderTailHash(
            this.sendId,
            file.id,
            req.offset,
            expectedTailHash,
          );
          acceptedOffset = matches ? req.offset : 0;
        } catch {
          acceptedOffset = 0;
        }
      }
    }

    await this.sendEncrypted(
      encodeJsonInner(INNER_RANGE_ACK, {
        fileId: file.id,
        ok: true,
        acceptedOffset,
        chunkSize: SENDER_CHUNK_SIZE,
      }),
    );

    this.phase = 'streaming';
    this.availableCredit = req.creditBytes;
    this.streamingAbort = false;
    this.bytesSentByFile.set(file.id, acceptedOffset);
    this.emit({ currentFile: file.relativePath });

    // Stream asynchronously so dc.onmessage continues receiving CREDIT_UPDATE / ERROR_ABORT
    void this.streamFile(file.id, file.sizeBytes, acceptedOffset).catch((err) => {
      if (!isTerminal(this.snapshot.status)) {
        void this.abortAndFail('STREAM_ERROR', err instanceof Error ? err.message : String(err));
      }
    });
  }

  private async waitForCredit(needed: number): Promise<void> {
    while (!this.streamingAbort && this.availableCredit < needed) {
      await new Promise<void>((resolve) => {
        this.creditWaiters.push(resolve);
      });
    }
  }

  private async waitForBufferDrain(): Promise<void> {
    while (!this.streamingAbort && this.dc && this.dc.readyState === 'open' && this.dc.bufferedAmount > SENDER_BUFFERED_HIGH) {
      await new Promise<void>((resolve) => {
        this.bufferWaiters.push(resolve);
      });
    }
  }

  private async streamFile(fileId: number, totalSize: number, startOffset: number): Promise<void> {
    if (!this.sendId) return;
    const channel = this.dc;
    let offset = startOffset;

    while (offset < totalSize) {
      if (channel !== this.dc || this.streamingAbort || isTerminal(this.snapshot.status)) return;
      const toRead = Math.min(SENDER_CHUNK_SIZE, totalSize - offset);
      await this.waitForCredit(toRead);
      if (channel !== this.dc || this.streamingAbort || isTerminal(this.snapshot.status)) return;
      await this.waitForBufferDrain();
      if (channel !== this.dc || this.streamingAbort || isTerminal(this.snapshot.status)) return;

      const chunkB64 = await this.p2pApi.p2pReadChunk(this.sendId, fileId, offset, toRead);
      if (channel !== this.dc || this.streamingAbort) return;
      const chunkBytes = base64ToBytes(chunkB64);
      if (chunkBytes.byteLength === 0) {
        throw new Error('Unexpected EOF reading file chunk');
      }

      this.availableCredit = Math.max(0, this.availableCredit - chunkBytes.byteLength);
      await this.sendEncrypted(encodeChunkInner(fileId, offset, chunkBytes));
      if (channel !== this.dc) return;
      offset += chunkBytes.byteLength;
      this.bytesSentByFile.set(fileId, offset);
      this.reportProgress(false);
    }

    if (channel !== this.dc || this.streamingAbort || isTerminal(this.snapshot.status)) return;
    const sha256 = await this.p2pApi.p2pFileSha256(this.sendId, fileId);
    if (channel !== this.dc || this.streamingAbort || isTerminal(this.snapshot.status)) return;
    this.verifiedSentHashes.set(fileId, sha256);
    this.completedOnChannel.add(fileId);

    await this.sendEncrypted(
      encodeJsonInner(INNER_FILE_COMPLETE, {
        fileId,
        totalBytes: totalSize,
        sha256,
      }),
    );

    if (channel !== this.dc) return;
    this.phase = 'ready';
    this.reportProgress(true);
  }

  private reportProgress(force: boolean): void {
    const now = performance.now();
    if (!force && now - this.lastProgressEmitMs < PROGRESS_INTERVAL_MS) return;
    this.lastProgressEmitMs = now;
    const targetIds = new Set(this.effectiveTargetFiles().map((f) => f.id));
    let totalSent = 0;
    for (const [fid, v] of this.bytesSentByFile.entries()) {
      if (targetIds.has(fid)) totalSent += v;
    }
    const elapsedSec = Math.max(0.1, (now - this.transferStartMs) / 1000);
    const speed = totalSent > 0 ? totalSent / elapsedSec : null;
    this.emit({ bytesTransferred: totalSent, speedBytesPerSec: speed });
  }

  private wakeWaiters(): void {
    this.streamingAbort = true;
    for (const w of this.creditWaiters) w();
    this.creditWaiters = [];
    for (const w of this.bufferWaiters) w();
    this.bufferWaiters = [];
  }

  private resetPeerConnectionOnly(): void {
    this.wakeWaiters();
    if (this.dc) {
      this.dc.onmessage = null;
      this.dc.onopen = null;
      this.dc.onclose = null;
      this.dc.onerror = null;
      this.dc.onbufferedamountlow = null;
      try {
        this.dc.close();
      } catch {
        // ignore
      }
      this.dc = null;
    }
    if (this.pc) {
      this.pc.onicecandidate = null;
      this.pc.oniceconnectionstatechange = null;
      try {
        this.pc.close();
      } catch {
        // ignore
      }
      this.pc = null;
    }
    if (this.connectTimer) {
      clearTimeout(this.connectTimer);
      this.connectTimer = null;
    }
    this.pendingIce = [];
    this.localFp = null;
    this.remoteFp = null;
    this.ephemeral = null;
    if (this.nonceS) {
      zeroize(this.nonceS);
      this.nonceS = null;
    }
    this.transcriptHash = null;
    this.authKey = null;
    this.cipher = null;
    this.phase = 'idle';
  }

  private async abortAndFail(code: string, message: string): Promise<void> {
    if (this.cipher && this.dc && this.dc.readyState === 'open') {
      try {
        await this.sendEncrypted(
          encodeJsonInner(INNER_ERROR_ABORT, { code, message: message.slice(0, 200) }),
        );
      } catch {
        // best effort
      }
    }
    await this.fail(message);
  }

  private async fail(message: string, isConnectivityError = false): Promise<void> {
    if (isTerminal(this.snapshot.status)) return;
    this.emit({
      status: 'failed',
      error: message,
      isConnectivityError,
      canExtendResume: false,
      resumeExpiresAt: null,
      speedBytesPerSec: null,
    });
    await this.cleanup(true);
  }

  extendResumeWindow(): boolean {
    if (!this.claimed || !this.signaling || isTerminal(this.snapshot.status)) {
      return false;
    }
    try {
      this.signaling.sendTransferInterrupted();
      return true;
    } catch {
      return false;
    }
  }

  async cancel(): Promise<void> {
    if (isTerminal(this.snapshot.status)) return;
    this.emit({ status: 'cancelled', speedBytesPerSec: null });
    if (this.cipher && this.dc && this.dc.readyState === 'open') {
      try {
        await this.sendEncrypted(
          encodeJsonInner(INNER_ERROR_ABORT, { code: 'USER_CANCELLED', message: 'Sender stopped sharing' }),
        );
      } catch {
        // best effort
      }
    }
    this.signaling?.sendBye('SENDER_CANCELLED');
    await this.cleanup(true);
  }

  private async cleanup(revokeOnServer: boolean): Promise<void> {
    this.resetPeerConnectionOnly();
    if (this.signaling) {
      this.signaling.close();
      this.signaling = null;
    }
    if (revokeOnServer && this.sessionId && this.senderToken) {
      const sid = this.sessionId;
      const tok = this.senderToken;
      this.sessionId = null;
      this.senderToken = null;
      await revokeSignalingSession(this.origin, sid, tok);
    }
    if (this.secretBytes) {
      zeroize(this.secretBytes);
      this.secretBytes = null;
    }
    if (this.resumeTokenBytes) {
      zeroize(this.resumeTokenBytes);
      this.resumeTokenBytes = null;
    }
    if (this.sendId) {
      const sid = this.sendId;
      this.sendId = null;
      await this.p2pApi.p2pCloseSend(sid).catch(() => {});
    }
  }
}

// ============================================================================
// P2pReceiverSession
// ============================================================================

export class P2pReceiverSession {
  private readonly onUpdate: SnapshotListener;

  private snapshot: P2pSessionSnapshot = {
    role: 'receiver',
    status: 'idle',
    shareUrl: null,
    sessionId: null,
    shareName: '',
    fileCount: 0,
    bytesTransferred: 0,
    totalBytes: 0,
    speedBytesPerSec: null,
    currentFile: '',
    error: null,
    isConnectivityError: false,
    publishedPath: null,
    jobId: null,
  };

  private destinationDir = '';
  private sessionId: string | null = null;
  private sessionIdBytes: Uint8Array | null = null;
  private secretBytes: Uint8Array | null = null;
  private resumeTokenBytes: Uint8Array | null = null;
  private resumeTokenHex: string | null = null;
  private resumeAuthKeyHex: string | null = null;
  private currentMode: number = MODE_INITIAL;
  private resumeCheckpoint: P2pResumeCheckpoint | null = null;

  private signaling: SignalingClient | null = null;
  private pc: RTCPeerConnection | null = null;
  private dc: RTCDataChannel | null = null;
  private pendingIce: RTCIceCandidateInit[] = [];
  private connectTimer: ReturnType<typeof setTimeout> | null = null;

  private phase: 'idle' | 'wait_hello' | 'wait_auth' | 'wait_manifest' | 'wait_range_ack' | 'receiving' | 'done' = 'idle';
  private localFp: string | null = null;
  private remoteFp: string | null = null;
  private ephemeral: EphemeralKeyPair | null = null;
  private nonceR: Uint8Array | null = null;
  private transcriptHash: Uint8Array | null = null;
  private authKey: CryptoKey | null = null;
  private cipher: SessionCipher | null = null;

  private manifest: ValidatedWireManifest | null = null;
  private receiveId: string | null = null;
  private completedFileIds = new Set<number>();
  private currentFileIndex = 0;
  private currentFileId: number | null = null;
  private requestedOffset = 0;
  private expectedFileOffset = 0;
  private totalReceivedBytes = 0;
  private outstandingCredit = 0;
  private ungrantedFlushedBytes = 0;
  private verifiedFiles: Array<{ fileId: number; size: number; sha256: string }> = [];
  private transferStartMs = 0;
  private lastProgressMs = 0;
  private lastCheckpointSaveMs = 0;
  private bytesSinceLastCheckpoint = 0;
  private dcQueue: Promise<void> = Promise.resolve();
  private sendQueue: Promise<void> = Promise.resolve();

  private readonly connectivity: P2pConnectivitySettings;

  constructor(onUpdate: SnapshotListener, connectivity?: P2pConnectivitySettings) {
    this.onUpdate = onUpdate;
    this.connectivity = connectivity ?? DEFAULT_P2P_CONNECTIVITY_SETTINGS;
  }

  getSnapshot(): P2pSessionSnapshot {
    return { ...this.snapshot };
  }

  private emit(patch: Partial<P2pSessionSnapshot>): void {
    this.snapshot = { ...this.snapshot, ...patch };
    this.onUpdate(this.getSnapshot());
  }

  private manifestsMatch(saved: P2pManifest, wire: ValidatedWireManifest): boolean {
    if (
      saved.rootName !== wire.shareName ||
      saved.isDirectory !== wire.isMultiFile ||
      saved.totalBytes !== wire.totalSize ||
      saved.files.length !== wire.files.length
    ) {
      return false;
    }
    for (let i = 0; i < saved.files.length; i += 1) {
      const a = saved.files[i];
      const b = wire.files[i];
      if (a.id !== b.id || a.relativePath !== b.relPath || a.sizeBytes !== b.size) {
        return false;
      }
    }
    return true;
  }

  async start(
    link: { sessionId: string; secret: string; signalingOrigin?: string },
    destinationDir: string,
  ): Promise<void> {
    this.sessionId = link.sessionId;
    this.destinationDir = destinationDir;
    this.emit({
      status: 'connecting',
      sessionId: link.sessionId,
      error: null,
      bytesTransferred: 0,
      speedBytesPerSec: null,
      isResuming: false,
    });

    try {
      this.sessionIdBytes = base64UrlDecode(link.sessionId);
      this.secretBytes = base64UrlDecode(link.secret);
      if (this.sessionIdBytes.byteLength !== 16 || this.secretBytes.byteLength !== 32) {
        throw new Error('Invalid P2P share link credentials');
      }

      let checkpoint: P2pResumeCheckpoint | null = null;
      try {
        checkpoint = await api.p2pLoadResumeState(link.sessionId);
      } catch {
        checkpoint = null;
      }

      const nowSec = Math.floor(Date.now() / 1000);
      if (
        checkpoint &&
        checkpoint.expiresAtUnix > nowSec &&
        HEX_64_RE.test(checkpoint.resumeTokenHex) &&
        HEX_64_RE.test(checkpoint.resumeAuthKeyHex)
      ) {
        this.resumeCheckpoint = checkpoint;
        this.currentMode = MODE_RESUME;
        this.resumeTokenHex = checkpoint.resumeTokenHex.toLowerCase();
        this.resumeAuthKeyHex = checkpoint.resumeAuthKeyHex.toLowerCase();
        this.resumeTokenBytes = hexToBytes(this.resumeTokenHex);
        this.completedFileIds = new Set(checkpoint.completedFileIds);
        if (checkpoint.destinationDir) {
          this.destinationDir = checkpoint.destinationDir;
        }
        this.emit({
          isResuming: true,
          shareName: checkpoint.manifest.rootName,
          fileCount: checkpoint.manifest.files.length,
          totalBytes: checkpoint.manifest.totalBytes,
        });
      } else {
        this.resumeCheckpoint = null;
        this.currentMode = MODE_INITIAL;
        this.completedFileIds.clear();
      }

      const origin = link.signalingOrigin || DEFAULT_SIGNALING_ORIGIN;
      this.signaling = new SignalingClient(
        {
          role: 'receiver',
          origin,
          sessionId: link.sessionId,
          mode: this.currentMode === MODE_RESUME ? 'resume' : 'initial',
          secretBytes: this.secretBytes,
          resumeTokenBytes: this.currentMode === MODE_RESUME ? this.resumeTokenBytes : null,
        },
        {
          onAuthOk: ({ iceServers }) => {
            const validatedIce = buildEffectiveIceServers(
              iceServers,
              this.connectivity.enableExtraStunServers,
            );
            this.setupPeerConnection(validatedIce);
          },
          onOffer: (sdp) => {
            void this.handleOffer(sdp);
          },
          onIceCandidate: (init) => {
            void this.handleRemoteIce(init);
          },
          onBye: () => {
            if (!isTerminal(this.snapshot.status)) {
              void this.fail('Sender closed the session', true);
            }
          },
          onPeerDisconnected: () => {
            if (!isTerminal(this.snapshot.status) && (!this.dc || this.dc.readyState !== 'open')) {
              void this.fail('Sender disconnected before connection was established', true);
            }
          },
          onSessionTerminal: (ev) => {
            if (!isTerminal(this.snapshot.status)) {
              void this.fail(`Session unavailable (${ev})`, false);
            }
          },
          onError: (_code, message) => {
            if (!isTerminal(this.snapshot.status)) {
              void this.fail(message, false);
            }
          },
          onClose: () => {
            if (!isTerminal(this.snapshot.status) && (!this.dc || this.dc.readyState !== 'open')) {
              void this.fail('Signaling connection closed', true);
            }
          },
        },
      );

      this.signaling.connect();
    } catch (err) {
      await this.fail(err instanceof Error ? err.message : String(err), false);
    }
  }

  private setupPeerConnection(iceServers: StunIceServer[]): void {
    const pc = new RTCPeerConnection({ iceServers });
    this.pc = pc;

    pc.onicecandidate = (ev) => {
      if (ev.candidate && this.signaling) {
        if (!this.connectivity.enableIceTcp && isTcpIceCandidate(ev.candidate.candidate)) {
          return;
        }
        this.signaling.sendIceCandidate(ev.candidate);
      }
    };

    pc.ondatachannel = (ev) => {
      const ch = ev.channel;
      if (!ch || ch.label !== DATA_CHANNEL_LABEL || this.dc) {
        try {
          ch?.close();
        } catch {
          // ignore
        }
        return;
      }
      this.attachDataChannel(ch);
    };

    pc.oniceconnectionstatechange = () => {
      if (this.pc !== pc || isTerminal(this.snapshot.status)) return;
      if (pc.iceConnectionState === 'failed') {
        void this.fail(
          'Direct P2P connection failed (strict NAT or firewall). Files are never relayed.',
          true,
          true,
        );
      }
    };

    this.connectTimer = setTimeout(() => {
      this.connectTimer = null;
      if (!isTerminal(this.snapshot.status) && (!this.dc || this.dc.readyState !== 'open')) {
        void this.fail('Timed out establishing direct P2P connection', true, true);
      }
    }, CONNECT_TIMEOUT_MS);
  }

  private async handleOffer(sdp: string): Promise<void> {
    if (!this.pc || isTerminal(this.snapshot.status)) return;
    try {
      this.remoteFp = extractDtlsFingerprint(sdp);
      await this.pc.setRemoteDescription({ type: 'offer', sdp });
      const queued = this.pendingIce;
      this.pendingIce = [];
      for (const c of queued) {
        await this.pc.addIceCandidate(c);
      }
      const answer = await this.pc.createAnswer();
      await this.pc.setLocalDescription(answer);
      const localSdp = this.pc.localDescription?.sdp || answer.sdp;
      if (!localSdp) throw new Error('Missing local answer SDP');
      this.localFp = extractDtlsFingerprint(localSdp);
      this.signaling?.sendAnswer(localSdp);
    } catch (err) {
      await this.fail(err instanceof Error ? err.message : String(err));
    }
  }

  private async handleRemoteIce(init: RTCIceCandidateInit): Promise<void> {
    if (!this.connectivity.enableIceTcp && isTcpIceCandidate(init.candidate)) {
      return;
    }
    if (!this.pc || !this.pc.remoteDescription) {
      this.pendingIce.push(init);
      return;
    }
    try {
      await this.pc.addIceCandidate(init);
    } catch {
      // ignore
    }
  }

  private attachDataChannel(channel: RTCDataChannel): void {
    this.dc = channel;
    channel.binaryType = 'arraybuffer';

    channel.onmessage = (event) => {
      if (this.dc !== channel || isTerminal(this.snapshot.status)) return;
      this.dcQueue = this.dcQueue.then(() =>
        this.handleDataChannelMessage(event.data).catch((err) => {
          void this.abortAndFail('PROTOCOL_ERROR', err instanceof Error ? err.message : String(err));
        }),
      );
    };

    channel.onclose = () => {
      if (this.dc !== channel || isTerminal(this.snapshot.status)) return;
      void this.fail('DataChannel closed before download completed', true);
    };

    channel.onerror = () => {
      if (this.dc !== channel || isTerminal(this.snapshot.status)) return;
      void this.fail('WebRTC DataChannel error', true);
    };

    if (channel.readyState === 'open') {
      void this.onDataChannelOpen();
    } else {
      channel.onopen = () => {
        void this.onDataChannelOpen();
      };
    }
  }

  private async onDataChannelOpen(): Promise<void> {
    if (this.connectTimer) {
      clearTimeout(this.connectTimer);
      this.connectTimer = null;
    }
    if (!this.dc || this.dc.readyState !== 'open') return;
    this.phase = 'wait_hello';
    this.emit({ status: 'handshaking', isConnectivityError: false });

    try {
      this.ephemeral = await generateEphemeralKeyPair();
      this.nonceR = randomBytes(32);
      const hello = encodeHello({
        type: MSG_HELLO_RECEIVER,
        mode: this.currentMode,
        publicKeyBytes: this.ephemeral.publicKeyBytes,
        nonce: this.nonceR,
      });
      this.dc.send(hello);
    } catch (err) {
      await this.fail(err instanceof Error ? err.message : String(err), false);
    }
  }

  private sendEncrypted(inner: Uint8Array): Promise<void> {
    const run = this.sendQueue.then(async () => {
      if (!this.cipher || !this.dc || this.dc.readyState !== 'open') {
        throw new Error('Encrypted DataChannel is not open');
      }
      const frame = await this.cipher.encrypt(inner);
      if (!this.dc || this.dc.readyState !== 'open') {
        throw new Error('DataChannel closed before send');
      }
      this.dc.send(frame);
    });
    this.sendQueue = run.catch(() => {});
    return run;
  }

  private async handleDataChannelMessage(rawData: unknown): Promise<void> {
    if (isTerminal(this.snapshot.status)) return;

    let bytes: Uint8Array;
    if (rawData instanceof ArrayBuffer) {
      bytes = new Uint8Array(rawData);
    } else if (rawData instanceof Blob) {
      bytes = new Uint8Array(await rawData.arrayBuffer());
    } else {
      throw new Error('Expected binary DataChannel frame');
    }

    if (this.phase === 'wait_hello') {
      const hello = decodeHello(bytes, MSG_HELLO_SENDER);
      if (hello.mode !== this.currentMode) {
        throw new Error('Sender handshake mode mismatch');
      }
      if (!this.sessionIdBytes || !this.secretBytes || !this.localFp || !this.remoteFp || !this.ephemeral || !this.nonceR) {
        throw new Error('Receiver handshake state missing');
      }
      this.transcriptHash = await computeTranscriptHash({
        sessionIdBytes: this.sessionIdBytes,
        mode: this.currentMode,
        fpSender: this.remoteFp,
        fpReceiver: this.localFp,
        pubSender: hello.publicKeyBytes,
        pubReceiver: this.ephemeral.publicKeyBytes,
        nonceSender: hello.nonce,
        nonceReceiver: this.nonceR,
      });
      const derived = await deriveHandshakeKeys({
        mode: this.currentMode,
        sessionIdBytes: this.sessionIdBytes,
        secretBytes: this.secretBytes,
        resumeTokenBytes: this.currentMode === MODE_RESUME ? this.resumeTokenBytes : null,
        localPrivateKey: this.ephemeral.privateKey,
        remotePublicKeyBytes: hello.publicKeyBytes,
        transcriptHash: this.transcriptHash,
      });
      this.authKey = derived.authKey;
      this.cipher = new SessionCipher({
        sessionKey: derived.sessionKey,
        sessionIdBytes: this.sessionIdBytes,
        localRole: 'receiver',
        epoch: 0,
      });
      this.ephemeral = null;

      const authReceiver = await computeAuthMessage(this.authKey, this.transcriptHash, 'receiver');
      if (!this.dc || this.dc.readyState !== 'open') return;
      this.dc.send(authReceiver);
      this.phase = 'wait_auth';
      return;
    }

    if (this.phase === 'wait_auth') {
      if (!this.authKey || !this.transcriptHash) throw new Error('Missing auth state');
      const ok = await verifyAuthMessage(this.authKey, this.transcriptHash, 'sender', bytes);
      this.authKey = null;
      if (!ok) {
        await this.fail('Sender authentication failed (check link integrity)', false);
        return;
      }
      this.phase = 'wait_manifest';
      return;
    }

    if (!this.cipher) throw new Error('Missing session cipher');
    const pt = await this.cipher.decrypt(bytes);
    if (pt.byteLength < 1) throw new Error('Empty encrypted message');
    const innerType = pt[0];

    if (innerType === INNER_ERROR_ABORT) {
      let reason = 'Sender aborted transfer';
      try {
        const obj = decodeJsonInner(pt, INNER_ERROR_ABORT);
        if (typeof obj.message === 'string' && obj.message.length > 0) reason = obj.message;
      } catch {
        // ignore
      }
      await this.fail(reason, false);
      return;
    }

    if (this.phase === 'wait_manifest') {
      if (innerType !== INNER_MANIFEST) {
        throw new Error('Expected MANIFEST');
      }
      const rawManifest = decodeJsonInner(pt, INNER_MANIFEST);
      const validated = validateManifest(rawManifest, this.currentMode);
      this.manifest = validated;

      if (this.currentMode === MODE_RESUME) {
        if (!this.resumeCheckpoint || !this.sessionId) {
          throw new Error('Missing local resume checkpoint');
        }
        if (!this.manifestsMatch(this.resumeCheckpoint.manifest, validated)) {
          throw new Error('Sender manifest does not match saved resume checkpoint');
        }
        const started = await api.p2pBeginResumeReceive(this.sessionId);
        this.receiveId = started.receiveId;
        this.transferStartMs = performance.now();

        let completedBytes = 0;
        let firstIncomplete = -1;
        for (let i = 0; i < validated.files.length; i += 1) {
          const f = validated.files[i];
          if (this.completedFileIds.has(f.id)) {
            completedBytes += f.size;
          } else if (firstIncomplete === -1) {
            firstIncomplete = i;
          }
        }

        if (firstIncomplete === -1) {
          this.totalReceivedBytes = completedBytes;
          this.emit({
            status: 'transferring',
            shareName: validated.shareName,
            fileCount: validated.files.length,
            bytesTransferred: completedBytes,
            totalBytes: validated.totalSize,
            jobId: started.jobId,
            isResuming: true,
          });
          await this.finalizeAllFiles();
          return;
        }

        this.currentFileIndex = firstIncomplete;
        const activeFile = validated.files[firstIncomplete];
        if (this.resumeCheckpoint.currentFileId === activeFile.id) {
          this.expectedFileOffset = Math.max(
            0,
            Math.min(this.resumeCheckpoint.currentFileOffset, activeFile.size),
          );
        } else {
          this.expectedFileOffset = 0;
        }
        this.totalReceivedBytes = completedBytes + this.expectedFileOffset;
        this.emit({
          status: 'transferring',
          shareName: validated.shareName,
          fileCount: validated.files.length,
          bytesTransferred: this.totalReceivedBytes,
          totalBytes: validated.totalSize,
          jobId: started.jobId,
          isResuming: true,
        });
        await this.requestCurrentFile();
        return;
      }

      this.resumeTokenBytes = validated.resumeTokenBytes;
      if (validated.resumeTokenBytes) {
        this.resumeTokenHex = bytesToHex(validated.resumeTokenBytes);
        const authKeyBytes = await deriveResumeAuthKey(validated.resumeTokenBytes);
        this.resumeAuthKeyHex = bytesToHex(authKeyBytes);
        zeroize(authKeyBytes);
      }

      const rustManifest: P2pManifest = {
        rootName: validated.shareName,
        isDirectory: validated.isMultiFile,
        totalBytes: validated.totalSize,
        files: validated.files.map((f) => ({
          id: f.id,
          relativePath: f.relPath,
          sizeBytes: f.size,
        })),
      };

      const started = await api.p2pBeginReceive(rustManifest, this.destinationDir);
      this.receiveId = started.receiveId;
      this.currentFileIndex = 0;
      this.currentFileId = validated.files[0]?.id ?? null;
      this.expectedFileOffset = 0;
      this.totalReceivedBytes = 0;
      this.bytesSinceLastCheckpoint = 0;
      this.transferStartMs = performance.now();
      this.lastCheckpointSaveMs = this.transferStartMs;

      if (this.sessionId && this.resumeTokenHex && this.resumeAuthKeyHex) {
        const nowSec = Math.floor(Date.now() / 1000);
        const initialCheckpoint: P2pResumeCheckpoint = {
          sessionId: this.sessionId,
          resumeTokenHex: this.resumeTokenHex,
          resumeAuthKeyHex: this.resumeAuthKeyHex,
          manifest: rustManifest,
          destinationDir: this.destinationDir,
          stagingDir: started.stagingDir,
          completedFileIds: [],
          currentFileId: this.currentFileId,
          currentFileOffset: 0,
          createdAtUnix: nowSec,
          expiresAtUnix: nowSec + P2P_LOCAL_RESUME_RETENTION_SECS,
        };
        // Persist initial resume checkpoint durably BEFORE sending REQUEST_RANGE
        // (which triggers sender CLAIM on the signaling server).
        await api.p2pSaveResumeState(initialCheckpoint);
        this.resumeCheckpoint = initialCheckpoint;
      }

      this.emit({
        status: 'transferring',
        shareName: validated.shareName,
        fileCount: validated.files.length,
        totalBytes: validated.totalSize,
        jobId: started.jobId,
        isResuming: false,
      });

      await this.requestCurrentFile();
      return;
    }

    if (this.phase === 'wait_range_ack') {
      if (innerType !== INNER_RANGE_ACK) {
        throw new Error('Expected RANGE_ACK');
      }
      const ack = decodeJsonInner<{
        fileId: number;
        ok: boolean;
        reason?: string;
        acceptedOffset: number;
        chunkSize: number;
      }>(pt, INNER_RANGE_ACK);
      const file = this.manifest?.files[this.currentFileIndex];
      if (
        !file ||
        ack.fileId !== file.id ||
        !ack.ok ||
        !Number.isSafeInteger(ack.acceptedOffset) ||
        ack.acceptedOffset < 0 ||
        ack.acceptedOffset > this.requestedOffset ||
        ack.acceptedOffset > file.size
      ) {
        throw new Error(ack.reason || 'Sender rejected range request');
      }

      if (ack.acceptedOffset < this.expectedFileOffset) {
        const rolledBack = this.expectedFileOffset - ack.acceptedOffset;
        this.totalReceivedBytes = Math.max(0, this.totalReceivedBytes - rolledBack);
        this.expectedFileOffset = ack.acceptedOffset;
      }

      if (this.receiveId && (this.currentMode === MODE_RESUME || this.requestedOffset > 0)) {
        await api.p2pTruncateReceiveFile(this.receiveId, file.id, ack.acceptedOffset);
      }

      this.phase = 'receiving';
      this.emit({ currentFile: file.relPath, bytesTransferred: this.totalReceivedBytes });
      return;
    }

    if (this.phase === 'receiving') {
      if (innerType === INNER_CHUNK) {
        await this.handleChunk(pt);
        return;
      }
      if (innerType === INNER_FILE_COMPLETE) {
        const obj = decodeJsonInner<{ fileId: number; totalBytes: number; sha256: string }>(
          pt,
          INNER_FILE_COMPLETE,
        );
        await this.handleFileComplete(obj);
        return;
      }
      throw new Error(`Unexpected inner message 0x${innerType.toString(16)} while receiving`);
    }
  }

  private async requestCurrentFile(): Promise<void> {
    if (!this.manifest) return;
    while (
      this.currentFileIndex < this.manifest.files.length &&
      this.completedFileIds.has(this.manifest.files[this.currentFileIndex].id)
    ) {
      this.currentFileIndex += 1;
      this.expectedFileOffset = 0;
    }
    if (this.currentFileIndex >= this.manifest.files.length) {
      await this.finalizeAllFiles();
      return;
    }

    const file = this.manifest.files[this.currentFileIndex];
    this.currentFileId = file.id;
    this.phase = 'wait_range_ack';
    this.requestedOffset = this.expectedFileOffset;
    this.outstandingCredit = RECEIVER_CREDIT_WINDOW;
    this.ungrantedFlushedBytes = 0;

    let tailHash: string | null = null;
    if (this.requestedOffset > 0 && this.receiveId) {
      try {
        tailHash = await api.p2pTailHash(this.receiveId, file.id, this.requestedOffset);
      } catch {
        tailHash = null;
      }
      if (!tailHash) {
        this.totalReceivedBytes = Math.max(0, this.totalReceivedBytes - this.requestedOffset);
        this.requestedOffset = 0;
        this.expectedFileOffset = 0;
      }
    }

    const reqPayload: Record<string, unknown> = {
      fileId: file.id,
      offset: this.requestedOffset,
      creditBytes: RECEIVER_CREDIT_WINDOW,
    };
    if (tailHash) {
      reqPayload.tailHash = tailHash;
    }

    await this.sendEncrypted(encodeJsonInner(INNER_REQUEST_RANGE, reqPayload));
  }

  private saveInFlightCheckpoint(): void {
    if (
      !this.resumeCheckpoint ||
      !this.sessionId ||
      !this.resumeTokenHex ||
      !this.resumeAuthKeyHex
    ) {
      return;
    }
    const updated: P2pResumeCheckpoint = {
      ...this.resumeCheckpoint,
      completedFileIds: Array.from(this.completedFileIds),
      currentFileId: this.currentFileId,
      currentFileOffset: this.expectedFileOffset,
      expiresAtUnix: Math.floor(Date.now() / 1000) + P2P_LOCAL_RESUME_RETENTION_SECS,
    };
    this.resumeCheckpoint = updated;
    void api.p2pSaveResumeState(updated).catch(() => {});
  }

  private async handleChunk(pt: Uint8Array): Promise<void> {
    if (!this.manifest || !this.receiveId) return;
    const file = this.manifest.files[this.currentFileIndex];
    const chunk = decodeChunkInner(pt);

    if (chunk.length <= 0 || chunk.fileId !== file.id || chunk.offset !== this.expectedFileOffset) {
      throw new Error('Invalid or out-of-order CHUNK');
    }
    if (chunk.offset + chunk.length > file.size) {
      throw new Error('CHUNK exceeds declared file size');
    }
    if (chunk.length > this.outstandingCredit) {
      throw new Error('Sender exceeded credit window');
    }

    this.outstandingCredit -= chunk.length;
    await api.p2pWriteChunk(this.receiveId, file.id, bytesToBase64(chunk.payload));

    this.expectedFileOffset += chunk.length;
    this.totalReceivedBytes += chunk.length;
    this.ungrantedFlushedBytes += chunk.length;
    this.bytesSinceLastCheckpoint += chunk.length;

    const now = performance.now();
    if (now - this.lastProgressMs >= PROGRESS_INTERVAL_MS) {
      this.lastProgressMs = now;
      const elapsedSec = Math.max(0.1, (now - this.transferStartMs) / 1000);
      const speed = this.totalReceivedBytes / elapsedSec;
      this.emit({ bytesTransferred: this.totalReceivedBytes, speedBytesPerSec: speed });
      void api.p2pUpdateReceiveProgress(this.receiveId, this.totalReceivedBytes, speed).catch(() => {});
    }

    if (
      this.bytesSinceLastCheckpoint >= CHECKPOINT_SAVE_BYTE_THRESHOLD ||
      now - this.lastCheckpointSaveMs >= CHECKPOINT_SAVE_INTERVAL_MS
    ) {
      this.bytesSinceLastCheckpoint = 0;
      this.lastCheckpointSaveMs = now;
      this.saveInFlightCheckpoint();
    }

    if (this.ungrantedFlushedBytes >= RECEIVER_CREDIT_GRANT_THRESHOLD && this.expectedFileOffset < file.size) {
      const grantBytes = this.ungrantedFlushedBytes;
      this.ungrantedFlushedBytes = 0;
      this.outstandingCredit += grantBytes;
      await this.sendEncrypted(
        encodeJsonInner(INNER_CREDIT_UPDATE, { fileId: file.id, grantBytes }),
      );
    }
  }

  private async handleFileComplete(payload: {
    fileId: number;
    totalBytes: number;
    sha256: string;
  }): Promise<void> {
    if (!this.manifest || !this.receiveId) return;
    const file = this.manifest.files[this.currentFileIndex];
    if (payload.fileId !== file.id || payload.totalBytes !== file.size || this.expectedFileOffset !== file.size) {
      throw new Error('File size mismatch on FILE_COMPLETE');
    }

    this.emit({ status: 'verifying' });
    await api.p2pFinishFile(this.receiveId, file.id, payload.sha256);
    this.completedFileIds.add(file.id);
    this.verifiedFiles.push({ fileId: file.id, size: file.size, sha256: payload.sha256.toLowerCase() });

    this.currentFileIndex += 1;
    this.expectedFileOffset = 0;
    this.currentFileId = this.manifest.files[this.currentFileIndex]?.id ?? null;
    this.bytesSinceLastCheckpoint = 0;
    this.lastCheckpointSaveMs = performance.now();
    this.saveInFlightCheckpoint();

    if (this.currentFileIndex < this.manifest.files.length) {
      this.emit({ status: 'transferring' });
      await this.requestCurrentFile();
      return;
    }

    await this.finalizeAllFiles();
  }

  private async finalizeAllFiles(): Promise<void> {
    if (!this.manifest || !this.receiveId) return;
    const publishedPath = await api.p2pFinalizeReceive(this.receiveId);
    this.receiveId = null;
    if (this.sessionId) {
      await api.p2pClearResumeState(this.sessionId).catch(() => {});
    }

    await this.sendEncrypted(
      encodeJsonInner(INNER_TRANSFER_COMPLETE_ACK, {
        mode: 'disk_saved',
        verifiedFiles: this.verifiedFiles,
      }),
    );

    this.phase = 'done';
    this.emit({
      status: 'completed',
      bytesTransferred: this.manifest.totalSize,
      speedBytesPerSec: null,
      publishedPath,
    });

    setTimeout(() => {
      this.closeTransportOnly();
    }, 250);
  }

  private closeTransportOnly(): void {
    if (this.connectTimer) {
      clearTimeout(this.connectTimer);
      this.connectTimer = null;
    }
    if (this.dc) {
      this.dc.onmessage = null;
      this.dc.onopen = null;
      this.dc.onclose = null;
      this.dc.onerror = null;
      try {
        this.dc.close();
      } catch {
        // ignore
      }
      this.dc = null;
    }
    if (this.pc) {
      this.pc.onicecandidate = null;
      this.pc.ondatachannel = null;
      this.pc.oniceconnectionstatechange = null;
      try {
        this.pc.close();
      } catch {
        // ignore
      }
      this.pc = null;
    }
    if (this.signaling) {
      this.signaling.close();
      this.signaling = null;
    }
    if (this.secretBytes) {
      zeroize(this.secretBytes);
      this.secretBytes = null;
    }
    if (this.resumeTokenBytes) {
      zeroize(this.resumeTokenBytes);
      this.resumeTokenBytes = null;
    }
    if (this.nonceR) {
      zeroize(this.nonceR);
      this.nonceR = null;
    }
    this.ephemeral = null;
    this.transcriptHash = null;
    this.authKey = null;
    this.cipher = null;
  }

  private async abortAndFail(code: string, message: string): Promise<void> {
    if (this.cipher && this.dc && this.dc.readyState === 'open') {
      try {
        await this.sendEncrypted(
          encodeJsonInner(INNER_ERROR_ABORT, { code, message: message.slice(0, 200) }),
        );
      } catch {
        // ignore
      }
    }
    await this.fail(message, false);
  }

  private async fail(
    message: string,
    preserveForResume = false,
    isConnectivityError = false,
  ): Promise<void> {
    if (isTerminal(this.snapshot.status)) return;
    this.emit({ status: 'failed', error: message, isConnectivityError, speedBytesPerSec: null });
    this.closeTransportOnly();
    if (this.receiveId) {
      const rid = this.receiveId;
      this.receiveId = null;
      if (
        preserveForResume &&
        this.sessionId &&
        this.resumeTokenHex &&
        this.resumeAuthKeyHex
      ) {
        try {
          await api.p2pPauseReceiveForResume({
            receiveId: rid,
            sessionId: this.sessionId,
            resumeTokenHex: this.resumeTokenHex,
            resumeAuthKeyHex: this.resumeAuthKeyHex,
            completedFileIds: Array.from(this.completedFileIds),
            currentFileId: this.currentFileId,
            currentFileOffset: this.expectedFileOffset,
          });
          return;
        } catch {
          // Fall back to aborting receive if checkpoint pause fails
        }
      }
      await api.p2pAbortReceive(rid, message).catch(() => {});
      if (!preserveForResume && this.sessionId) {
        await api.p2pClearResumeState(this.sessionId).catch(() => {});
      }
    }
  }

  async cancel(): Promise<void> {
    if (isTerminal(this.snapshot.status)) return;
    this.emit({ status: 'cancelled', speedBytesPerSec: null });
    if (this.cipher && this.dc && this.dc.readyState === 'open') {
      try {
        await this.sendEncrypted(
          encodeJsonInner(INNER_ERROR_ABORT, { code: 'USER_CANCELLED', message: 'Receiver cancelled' }),
        );
      } catch {
        // ignore
      }
    }
    this.signaling?.sendBye('RECEIVER_CANCELLED');
    this.closeTransportOnly();
    if (this.receiveId) {
      const rid = this.receiveId;
      this.receiveId = null;
      await api.p2pAbortReceive(rid, 'Cancelled by user').catch(() => {});
    }
    if (this.sessionId) {
      await api.p2pClearResumeState(this.sessionId).catch(() => {});
    }
  }
}
