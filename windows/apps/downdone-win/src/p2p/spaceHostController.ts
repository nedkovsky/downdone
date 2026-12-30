import type { DownloadAPI } from '../../../../../Server/signaling/public/assets/space-transfer.js';
import type { SpaceHostEvent } from './spaceHost.ts';
import type { SharedSpaceSummaryDto, SpaceLifecycleResultDto } from '../types/ipc.ts';

export type SpaceHostPhase = 'idle' | 'starting' | 'ready' | 'stopped' | 'error';

export type SpaceHostErrorCode =
  | 'UNAVAILABLE'
  | 'ROTATE_REQUIRED'
  | 'UNAUTHORIZED'
  | 'OWNER_MISMATCH'
  | 'ORIGIN_MISMATCH'
  | 'HOST_CREDENTIAL_MISSING'
  | 'REGISTRATION_UNCERTAIN'
  | 'INVALID_CREDENTIAL'
  | 'SECRET_STORE_UNAVAILABLE'
  | 'REDIRECT_BLOCKED'
  | 'NETWORK_ERROR'
  | 'SPACE_CLOSED'
  | 'SPACE_EXPIRED'
  | 'INVITE_INVALID'
  | 'SPACE_UNAVAILABLE'
  | 'REGISTRATION_FAILED'
  | 'INVALID_INVITATION'
  | 'DECISION_FAILED'
  | 'START_FAILED'
  | 'ENDED'
  | 'TIMEOUT'
  | 'CONNECTION_FAILED'
  | 'DISCONNECTED'
  | 'HOST_AUTH_FAILED'
  | 'SIGNALING_ERROR'
  | 'INVALID_CHALLENGE'
  | 'INVALID_MESSAGE'
  | 'CROSS_SPACE'
  | 'INVALID_ROLE'
  | 'STORE_FAILED';

export interface PendingJoinRequest {
  requestId: string;
  displayName: string;
  deciding: boolean;
}

export interface ConnectedGuest {
  peerId: string;
  role: 'viewer' | 'member';
}

export interface SpaceHostSessionState {
  phase: SpaceHostPhase;
  spaceId: string | null;
  inviteUrl: string | null;
  pin: string | null;
  hostControlAvailable: boolean | null;
  pendingRequests: readonly PendingJoinRequest[];
  connectedPeers: readonly ConnectedGuest[];
  endedCode: string | null;
  errorCode: SpaceHostErrorCode | null;
}

export const initialSpaceHostState: SpaceHostSessionState = {
  phase: 'idle',
  spaceId: null,
  inviteUrl: null,
  pin: null,
  hostControlAvailable: null,
  pendingRequests: [],
  connectedPeers: [],
  endedCode: null,
  errorCode: null,
};

export interface SpaceHostHandle {
  downloads?: DownloadAPI & {fileStatus(id: string): {isOriginalVerified: boolean} | null};
  close(): void;
  decide(requestId: string, approve: boolean): Promise<void>;
}

export type SpaceHostStarter = (
  spaceId: string,
  notify: (event: SpaceHostEvent) => void,
  options?: { onCatalogChanged?: (revision: string) => void },
) => Promise<SpaceHostHandle>;

export interface SpaceHostControllerOptions {
  isDev: boolean;
  onChange: (state: SpaceHostSessionState) => void;
  onMembersChanged?: (spaceId: string) => void;
  onCatalogChanged?: (spaceId: string, revision: string) => void;
  canStart?: (spaceId: string) => boolean;
}

const KNOWN_ENDED_CODES = new Set<string>([
  'CANCELLED',
  'SPACE_PAUSED',
  'SPACE_SAVED',
  'SPACE_CLOSED',
  'SPACE_EXPIRED',
  'TIMEOUT',
  'CONNECTION_FAILED',
  'DISCONNECTED',
  'HOST_AUTH_FAILED',
  'HOST_CREDENTIAL_MISSING',
  'SECRET_STORE_UNAVAILABLE',
  'OWNER_MISMATCH',
  'ORIGIN_MISMATCH',
  'INVALID_CREDENTIAL',
  'REDIRECT_BLOCKED',
  'NETWORK_ERROR',
  'SIGNALING_ERROR',
  'INVALID_CHALLENGE',
  'INVALID_MESSAGE',
  'CROSS_SPACE',
  'INVALID_ROLE',
  'STORE_FAILED',
  'DECISION_FAILED',
]);

const STOPPED_ENDED_CODES = new Set<string>([
  'CANCELLED',
  'SPACE_PAUSED',
  'SPACE_SAVED',
  'SPACE_CLOSED',
  'SPACE_EXPIRED',
]);

function extractErrorCode(error: unknown): string {
  if (typeof error === 'object' && error !== null && 'code' in error) {
    const code = (error as { code: unknown }).code;
    if (typeof code === 'string') return code;
  }
  return '';
}

function extractMessage(error: unknown): string {
  if (typeof error === 'string') return error;
  if (error instanceof Error) return error.message;
  if (typeof error === 'object' && error !== null && 'message' in error) {
    const message = (error as { message: unknown }).message;
    if (typeof message === 'string') return message;
  }
  return '';
}

export function sanitizeStartError(error: unknown): SpaceHostErrorCode {
  const code = extractErrorCode(error);
  switch (code) {
    case 'HOST_CREDENTIAL_MISSING':
    case 'SECRET_STORE_UNAVAILABLE':
    case 'OWNER_MISMATCH':
    case 'ORIGIN_MISMATCH':
    case 'INVALID_CREDENTIAL':
    case 'REDIRECT_BLOCKED':
    case 'NETWORK_ERROR':
    case 'SPACE_CLOSED':
    case 'SPACE_EXPIRED':
    case 'UNAUTHORIZED':
    case 'INVITE_INVALID':
    case 'REGISTRATION_FAILED':
    case 'INVALID_CHALLENGE':
    case 'STORE_FAILED':
      return code;
    case 'SPACE_NOT_FOUND':
    case 'SPACE_PAUSED':
      return 'SPACE_UNAVAILABLE';
  }
  const message = extractMessage(error);
  if (message.includes('Shared spaces unavailable')) return 'UNAVAILABLE';
  if (message.includes('Rotate invitation')) return 'ROTATE_REQUIRED';
  if (message.includes('SECRET_STORE_UNAVAILABLE')) return 'SECRET_STORE_UNAVAILABLE';
  if (message.includes('HOST_CREDENTIAL_MISSING')) return 'HOST_CREDENTIAL_MISSING';
  if (message.includes('OWNER_MISMATCH')) return 'OWNER_MISMATCH';
  if (message.includes('ORIGIN_MISMATCH')) return 'ORIGIN_MISMATCH';
  if (message.includes('REDIRECT_BLOCKED')) return 'REDIRECT_BLOCKED';
  if (message.includes('NETWORK_ERROR')) return 'NETWORK_ERROR';
  if (message.includes('SPACE_CLOSED')) return 'SPACE_CLOSED';
  if (message.includes('SPACE_EXPIRED')) return 'SPACE_EXPIRED';
  if (/unauthorized role/i.test(message) || message.includes('UnauthorizedRole')) {
    return 'UNAUTHORIZED';
  }
  if (/invite revoked|invite expired/i.test(message) || message.includes('InviteRevoked')) {
    return 'INVITE_INVALID';
  }
  if (/space expired|space closed|space paused|space not found/i.test(message)
    || /SpaceExpired|SpaceClosed|SpacePaused|SpaceNotFound/.test(message)) {
    return 'SPACE_UNAVAILABLE';
  }
  if (message.includes('Cannot register space')) return 'REGISTRATION_FAILED';
  if (message.includes('Invalid host invitation') || message.includes('Invalid invite key')) {
    return 'INVALID_INVITATION';
  }
  return 'START_FAILED';
}

export function sanitizeEndedCode(code: unknown): string {
  return typeof code === 'string' && KNOWN_ENDED_CODES.has(code) ? code : 'ENDED';
}

export function isHostSessionActive(phase: SpaceHostPhase): boolean {
  return phase === 'starting' || phase === 'ready';
}

export function isSpaceActionBlockedWhileHosting(phase: SpaceHostPhase): boolean {
  return isHostSessionActive(phase);
}

export async function copyHostText(
  value: string | null,
  writeText?: (text: string) => Promise<void>,
): Promise<boolean> {
  if (!value) return false;
  const writer = writeText
    ?? (typeof navigator !== 'undefined' && navigator.clipboard?.writeText
      ? (text: string) => navigator.clipboard.writeText(text)
      : undefined);
  if (!writer) return false;
  try {
    await writer(value);
    return true;
  } catch {
    return false;
  }
}

interface ActiveRun {
  id: number;
  spaceId: string;
  handle: SpaceHostHandle | null;
  cancelled: boolean;
  ended: boolean;
  decidingIds: Set<string>;
}

function safeClose(handle: SpaceHostHandle): void {
  try { handle.close(); } catch {}
}

export class SpaceHostController {
  private readonly starter: SpaceHostStarter;
  private readonly isDev: boolean;
  private readonly onChange: (state: SpaceHostSessionState) => void;
  private readonly onMembersChanged?: (spaceId: string) => void;
  private readonly onCatalogChanged?: (spaceId: string, revision: string) => void;
  private readonly canStart?: (spaceId: string) => boolean;

  private state: SpaceHostSessionState = { ...initialSpaceHostState };
  private activeRun: ActiveRun | null = null;
  private nextRunId = 1;
  private disposed = false;

  constructor(starter: SpaceHostStarter, options: SpaceHostControllerOptions) {
    this.starter = starter;
    this.isDev = options.isDev;
    this.onChange = options.onChange;
    this.onMembersChanged = options.onMembersChanged;
    this.onCatalogChanged = options.onCatalogChanged;
    this.canStart = options.canStart;
  }

  getState(): SpaceHostSessionState {
    return this.state;
  }

  private emit(next: SpaceHostSessionState): void {
    if (this.disposed) return;
    this.state = next;
    this.onChange(this.state);
  }

  private clearToPhase(
    phase: SpaceHostPhase,
    spaceId: string | null,
    endedCode: string | null,
    errorCode: SpaceHostErrorCode | null,
  ): void {
    this.emit({
      phase,
      spaceId,
      inviteUrl: null,
      pin: null,
      hostControlAvailable: null,
      pendingRequests: [],
      connectedPeers: [],
      endedCode,
      errorCode,
    });
  }

  private isRunCurrent(run: ActiveRun): boolean {
    return !this.disposed && this.activeRun === run && !run.cancelled && !run.ended;
  }

  async start(spaceId: string): Promise<boolean> {
    if (this.disposed || !spaceId || this.activeRun !== null) return false;
    if (this.canStart && !this.canStart(spaceId)) return false;
    if (!this.isDev) {
      this.clearToPhase('error', spaceId, null, 'UNAVAILABLE');
      return false;
    }

    const run: ActiveRun = {
      id: this.nextRunId++,
      spaceId,
      handle: null,
      cancelled: false,
      ended: false,
      decidingIds: new Set<string>(),
    };
    this.activeRun = run;
    this.clearToPhase('starting', spaceId, null, null);

    try {
      const handle = await this.starter(
        spaceId,
        event => this.handleEvent(run, event),
        { onCatalogChanged: revision => this.handleCatalogChanged(run, revision) },
      );
      if (!this.isRunCurrent(run)) {
        safeClose(handle);
        return false;
      }
      run.handle = handle;
      return true;
    } catch (error) {
      if (!this.isRunCurrent(run)) return false;
      this.activeRun = null;
      this.clearToPhase('error', spaceId, null, sanitizeStartError(error));
      return false;
    }
  }

  private handleEvent(run: ActiveRun, event: SpaceHostEvent): void {
    if (!this.isRunCurrent(run)) return;

    switch (event.type) {
      case 'ready': {
        const validUrl = typeof event.inviteUrl === 'string' && event.inviteUrl.length > 0;
        const validPin = typeof event.pin === 'string' && /^[0-9]{4}$/.test(event.pin);
        if (!validUrl || !validPin) {
          run.ended = true;
          this.activeRun = null;
          const handle = run.handle;
          this.clearToPhase('error', run.spaceId, null, 'INVALID_INVITATION');
          if (handle) safeClose(handle);
          return;
        }
        this.emit({
          ...this.state,
          phase: 'ready',
          inviteUrl: event.inviteUrl,
          pin: event.pin,
          hostControlAvailable: event.hostControlAvailable ?? true,
          endedCode: null,
          errorCode: null,
        });
        return;
      }
      case 'pending': {
        if (
          run.decidingIds.has(event.requestId)
          || this.state.pendingRequests.some(req => req.requestId === event.requestId)
        ) {
          return;
        }
        this.emit({
          ...this.state,
          pendingRequests: [
            ...this.state.pendingRequests,
            { requestId: event.requestId, displayName: event.displayName, deciding: false },
          ],
        });
        return;
      }
      case 'admitted': {
        // Never correlate pendingRequests by displayName; admitted carries no requestId.
        const existingIndex = this.state.connectedPeers.findIndex(p => p.peerId === event.peerId);
        const nextPeers = existingIndex >= 0
          ? this.state.connectedPeers.map((p, i) =>
            i === existingIndex ? { peerId: event.peerId, role: event.role } : p)
          : [...this.state.connectedPeers, { peerId: event.peerId, role: event.role }];
        this.emit({ ...this.state, connectedPeers: nextPeers });
        this.onMembersChanged?.(run.spaceId);
        return;
      }
      case 'left': {
        const nextPending = this.state.pendingRequests.filter(req => req.requestId !== event.requestId);
        const nextPeers = this.state.connectedPeers.filter(peer => peer.peerId !== event.peerId);
        const pendingChanged = nextPending.length !== this.state.pendingRequests.length;
        const peersChanged = nextPeers.length !== this.state.connectedPeers.length;
        if (pendingChanged || peersChanged) {
          this.emit({
            ...this.state,
            pendingRequests: nextPending,
            connectedPeers: nextPeers,
          });
        }
        if (peersChanged) {
          this.onMembersChanged?.(run.spaceId);
        }
        return;
      }
      case 'ended': {
        run.ended = true;
        this.activeRun = null;
        const hadConnected = this.state.connectedPeers.length > 0;
        const code = sanitizeEndedCode(event.code);
        if (STOPPED_ENDED_CODES.has(code)) {
          this.clearToPhase('stopped', run.spaceId, code, null);
        } else {
          this.clearToPhase('error', run.spaceId, code, code as SpaceHostErrorCode);
        }
        if (hadConnected && !this.disposed) {
          this.onMembersChanged?.(run.spaceId);
        }
        return;
      }
      case 'answer':
      case 'ice':
        return;
    }
  }

  private handleCatalogChanged(run: ActiveRun, revision: string): void {
    if (!this.isRunCurrent(run)) return;
    this.onCatalogChanged?.(run.spaceId, revision);
  }

  downloads(spaceId: string) {
    const run = this.activeRun;
    return run && this.isRunCurrent(run) && run.spaceId === spaceId ? run.handle?.downloads : undefined;
  }

  async decide(requestId: string, approve: boolean): Promise<boolean> {
    const run = this.activeRun;
    if (this.disposed || !run || run.cancelled || run.ended || !run.handle) return false;
    if (run.decidingIds.has(requestId)) return false;
    if (!this.state.pendingRequests.some(req => req.requestId === requestId)) return false;

    run.decidingIds.add(requestId);
    this.emit({
      ...this.state,
      pendingRequests: this.state.pendingRequests.filter(req => req.requestId !== requestId),
    });

    try {
      await run.handle.decide(requestId, approve);
      return true;
    } catch {
      if (this.isRunCurrent(run)) {
        run.ended = true;
        this.activeRun = null;
        const handle = run.handle;
        this.clearToPhase('error', run.spaceId, 'DECISION_FAILED', 'DECISION_FAILED');
        if (handle) safeClose(handle);
      }
      return false;
    }
  }

  stop(): boolean {
    const run = this.activeRun;
    if (this.disposed || !run) return false;

    run.cancelled = true;
    this.activeRun = null;
    const { handle, spaceId } = run;
    const hadConnected = this.state.connectedPeers.length > 0;
    this.clearToPhase('stopped', spaceId, 'CANCELLED', null);
    if (handle) safeClose(handle);
    if (hadConnected && !this.disposed) {
      this.onMembersChanged?.(spaceId);
    }
    return true;
  }

  switchSpace(nextSpaceId: string | null): boolean {
    if (this.disposed) return false;
    if (this.activeRun && this.activeRun.spaceId !== nextSpaceId) {
      const run = this.activeRun;
      run.cancelled = true;
      this.activeRun = null;
      this.emit({ ...initialSpaceHostState, spaceId: nextSpaceId });
      if (run.handle) safeClose(run.handle);
      return true;
    }
    if (!this.activeRun && this.state.spaceId !== nextSpaceId) {
      this.emit({ ...initialSpaceHostState, spaceId: nextSpaceId });
      return false;
    }
    return false;
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    const run = this.activeRun;
    this.activeRun = null;
    this.state = { ...initialSpaceHostState };
    if (run) {
      run.cancelled = true;
      if (run.handle) safeClose(run.handle);
    }
  }
}

export type ManualApprovalErrorCode =
  | 'UNAVAILABLE'
  | 'UNAUTHORIZED'
  | 'SPACE_UNAVAILABLE'
  | 'SAVE_FAILED';

export interface ManualApprovalState {
  spaceId: string | null;
  saving: boolean;
  errorCode: ManualApprovalErrorCode | null;
}

export const initialManualApprovalState: ManualApprovalState = {
  spaceId: null,
  saving: false,
  errorCode: null,
};

export function sanitizeManualApprovalError(error: unknown): ManualApprovalErrorCode {
  const message = extractMessage(error);
  if (message.includes('Shared spaces unavailable')) return 'UNAVAILABLE';
  if (/unauthorized role/i.test(message) || message.includes('UnauthorizedRole')) {
    return 'UNAUTHORIZED';
  }
  if (/space expired|space closed|space not found/i.test(message)
    || /SpaceExpired|SpaceClosed|SpaceNotFound/.test(message)) {
    return 'SPACE_UNAVAILABLE';
  }
  return 'SAVE_FAILED';
}

export interface SpaceManualApprovalControllerOptions {
  isDev: boolean;
  save: (spaceId: string, enabled: boolean) => Promise<SharedSpaceSummaryDto>;
  isBlocked: () => boolean;
  onChange: (state: ManualApprovalState) => void;
  onSaved: (summary: SharedSpaceSummaryDto) => void;
}

export class SpaceManualApprovalController {
  private readonly isDev: boolean;
  private readonly save: (spaceId: string, enabled: boolean) => Promise<SharedSpaceSummaryDto>;
  private readonly isBlocked: () => boolean;
  private readonly onChange: (state: ManualApprovalState) => void;
  private readonly onSaved: (summary: SharedSpaceSummaryDto) => void;

  private state: ManualApprovalState = { ...initialManualApprovalState };
  private activeSpaceId: string | null = null;
  private readonly inFlight = new Set<string>();
  private disposed = false;

  constructor(options: SpaceManualApprovalControllerOptions) {
    this.isDev = options.isDev;
    this.save = options.save;
    this.isBlocked = options.isBlocked;
    this.onChange = options.onChange;
    this.onSaved = options.onSaved;
  }

  getState(): ManualApprovalState {
    return this.state;
  }

  isSaving(spaceId: string | null): boolean {
    return Boolean(spaceId && this.inFlight.has(spaceId));
  }

  private emit(next: ManualApprovalState): void {
    if (this.disposed) return;
    this.state = next;
    this.onChange(this.state);
  }

  switchSpace(nextSpaceId: string | null): void {
    if (this.disposed) return;
    if (this.activeSpaceId === nextSpaceId && this.state.spaceId === nextSpaceId) return;
    this.activeSpaceId = nextSpaceId;
    this.emit({
      spaceId: nextSpaceId,
      saving: Boolean(nextSpaceId && this.inFlight.has(nextSpaceId)),
      errorCode: null,
    });
  }

  async setEnabled(spaceId: string, enabled: boolean): Promise<boolean> {
    if (
      this.disposed
      || !spaceId
      || this.activeSpaceId !== spaceId
      || this.inFlight.has(spaceId)
      || this.isBlocked()
    ) {
      return false;
    }
    if (!this.isDev) {
      this.emit({ spaceId, saving: false, errorCode: 'UNAVAILABLE' });
      return false;
    }

    this.inFlight.add(spaceId);
    this.emit({ spaceId, saving: true, errorCode: null });

    try {
      const summary = await this.save(spaceId, enabled);
      this.inFlight.delete(spaceId);
      if (this.disposed || this.activeSpaceId !== spaceId) return false;
      if (!summary || summary.spaceId !== spaceId || typeof summary.manualApproval !== 'boolean') {
        this.emit({ spaceId, saving: false, errorCode: 'SAVE_FAILED' });
        return false;
      }
      this.emit({ spaceId, saving: false, errorCode: null });
      this.onSaved(summary);
      return true;
    } catch (error) {
      this.inFlight.delete(spaceId);
      if (this.disposed || this.activeSpaceId !== spaceId) return false;
      this.emit({ spaceId, saving: false, errorCode: sanitizeManualApprovalError(error) });
      return false;
    }
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.inFlight.clear();
    this.activeSpaceId = null;
    this.state = { ...initialManualApprovalState };
  }
}

export type SpaceLifecycleAction = 'pause' | 'reopen' | 'save' | 'delete';

export type SpaceLifecycleErrorCode =
  | 'UNAVAILABLE'
  | 'UNAUTHORIZED'
  | 'OWNER_MISMATCH'
  | 'ORIGIN_MISMATCH'
  | 'HOST_CREDENTIAL_MISSING'
  | 'REGISTRATION_UNCERTAIN'
  | 'INVALID_CREDENTIAL'
  | 'SECRET_STORE_UNAVAILABLE'
  | 'ROOM_NOT_FOUND'
  | 'SPACE_CLOSED'
  | 'SPACE_EXPIRED'
  | 'REDIRECT_BLOCKED'
  | 'RATE_LIMITED'
  | 'NETWORK_ERROR'
  | 'LOCAL_PERSIST_FAILED'
  | 'TRANSITION_IN_PROGRESS'
  | 'ACTION_FAILED';

export interface SpaceLifecycleOutcome {
  action: SpaceLifecycleAction;
  scope: 'remote' | 'local';
  serverConfirmed: boolean;
}

export interface SpaceLifecycleState {
  spaceId: string | null;
  busyAction: SpaceLifecycleAction | null;
  errorCode: SpaceLifecycleErrorCode | null;
  lastOutcome: SpaceLifecycleOutcome | null;
}

export const initialSpaceLifecycleState: SpaceLifecycleState = {
  spaceId: null,
  busyAction: null,
  errorCode: null,
  lastOutcome: null,
};

export function sanitizeLifecycleError(error: unknown): SpaceLifecycleErrorCode {
  const code = extractErrorCode(error);
  switch (code) {
    case 'UNAUTHORIZED':
    case 'OWNER_MISMATCH':
    case 'ORIGIN_MISMATCH':
    case 'HOST_CREDENTIAL_MISSING':
    case 'REGISTRATION_UNCERTAIN':
    case 'INVALID_CREDENTIAL':
    case 'SECRET_STORE_UNAVAILABLE':
    case 'ROOM_NOT_FOUND':
    case 'SPACE_CLOSED':
    case 'SPACE_EXPIRED':
    case 'REDIRECT_BLOCKED':
    case 'RATE_LIMITED':
    case 'NETWORK_ERROR':
    case 'LOCAL_PERSIST_FAILED':
    case 'TRANSITION_IN_PROGRESS':
      return code;
  }
  const message = extractMessage(error);
  if (message.includes('Shared spaces unavailable')) return 'UNAVAILABLE';
  if (message.includes('LOCAL_PERSIST_FAILED')) return 'LOCAL_PERSIST_FAILED';
  if (message.includes('SECRET_STORE_UNAVAILABLE')) return 'SECRET_STORE_UNAVAILABLE';
  if (message.includes('HOST_CREDENTIAL_MISSING')) return 'HOST_CREDENTIAL_MISSING';
  if (message.includes('REGISTRATION_UNCERTAIN')) return 'REGISTRATION_UNCERTAIN';
  if (message.includes('ROOM_NOT_FOUND')) return 'ROOM_NOT_FOUND';
  if (message.includes('OWNER_MISMATCH')) return 'OWNER_MISMATCH';
  if (message.includes('ORIGIN_MISMATCH')) return 'ORIGIN_MISMATCH';
  if (message.includes('REDIRECT_BLOCKED')) return 'REDIRECT_BLOCKED';
  if (message.includes('NETWORK_ERROR')) return 'NETWORK_ERROR';
  if (message.includes('RATE_LIMITED')) return 'RATE_LIMITED';
  if (message.includes('TRANSITION_IN_PROGRESS')) return 'TRANSITION_IN_PROGRESS';
  if (/space closed/i.test(message) || message.includes('SPACE_CLOSED')) return 'SPACE_CLOSED';
  if (/space expired/i.test(message) || message.includes('SPACE_EXPIRED')) return 'SPACE_EXPIRED';
  if (/unauthorized/i.test(message)) return 'UNAUTHORIZED';
  return 'ACTION_FAILED';
}

export interface SpaceLifecycleControllerOptions {
  isDev: boolean;
  onChange: (state: SpaceLifecycleState) => void;
  onCompleted?: (
    spaceId: string,
    action: SpaceLifecycleAction,
    result: SpaceLifecycleResultDto,
  ) => void;
}

export class SpaceLifecycleController {
  private readonly isDev: boolean;
  private readonly onChange: (state: SpaceLifecycleState) => void;
  private readonly onCompleted?: (
    spaceId: string,
    action: SpaceLifecycleAction,
    result: SpaceLifecycleResultDto,
  ) => void;

  private state: SpaceLifecycleState = { ...initialSpaceLifecycleState };
  private activeSpaceId: string | null = null;
  private readonly inFlight = new Map<string, SpaceLifecycleAction>();
  private disposed = false;

  constructor(options: SpaceLifecycleControllerOptions) {
    this.isDev = options.isDev;
    this.onChange = options.onChange;
    this.onCompleted = options.onCompleted;
  }

  getState(): SpaceLifecycleState {
    return this.state;
  }

  isBusy(spaceId: string | null): boolean {
    return Boolean(spaceId && this.inFlight.has(spaceId));
  }

  private emit(next: SpaceLifecycleState): void {
    if (this.disposed) return;
    this.state = next;
    this.onChange(this.state);
  }

  switchSpace(nextSpaceId: string | null): void {
    if (this.disposed) return;
    if (this.activeSpaceId === nextSpaceId && this.state.spaceId === nextSpaceId) return;
    this.activeSpaceId = nextSpaceId;
    this.emit({
      spaceId: nextSpaceId,
      busyAction: nextSpaceId ? (this.inFlight.get(nextSpaceId) ?? null) : null,
      errorCode: null,
      lastOutcome: null,
    });
  }

  async run(
    spaceId: string,
    action: SpaceLifecycleAction,
    execute: () => Promise<SpaceLifecycleResultDto>,
  ): Promise<boolean> {
    if (
      this.disposed
      || !spaceId
      || this.activeSpaceId !== spaceId
      || this.inFlight.has(spaceId)
    ) {
      return false;
    }
    if (!this.isDev) {
      this.emit({
        spaceId,
        busyAction: null,
        errorCode: 'UNAVAILABLE',
        lastOutcome: null,
      });
      return false;
    }

    this.inFlight.set(spaceId, action);
    this.emit({
      spaceId,
      busyAction: action,
      errorCode: null,
      lastOutcome: null,
    });

    try {
      const result = await execute();
      this.inFlight.delete(spaceId);
      if (this.disposed) return false;
      this.onCompleted?.(spaceId, action, result);
      if (this.activeSpaceId !== spaceId) return false;
      this.emit({
        spaceId,
        busyAction: null,
        errorCode: null,
        lastOutcome: {
          action,
          scope: result.scope,
          serverConfirmed: result.serverConfirmed,
        },
      });
      return true;
    } catch (error) {
      this.inFlight.delete(spaceId);
      if (this.disposed || this.activeSpaceId !== spaceId) return false;
      this.emit({
        spaceId,
        busyAction: null,
        errorCode: sanitizeLifecycleError(error),
        lastOutcome: null,
      });
      return false;
    }
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.inFlight.clear();
    this.activeSpaceId = null;
    this.state = { ...initialSpaceLifecycleState };
  }
}
