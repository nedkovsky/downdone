export type SpaceFileAvailability =
  | 'available'
  | 'owner_offline'
  | 'organizer_offline'
  | 'volume_disconnected'
  | 'file_moved'
  | 'version_changed'
  | 'access_denied'
  | 'unpublished';

export type SpaceFileVerificationState =
  | 'not_applicable'
  | 'pending'
  | 'verified'
  | 'failed';

export type SpaceBindingHealth =
  | 'available'
  | 'volume_disconnected'
  | 'file_moved'
  | 'version_changed'
  | 'access_denied';

export type SpaceFileAvailabilityReason =
  | 'not_file_item'
  | 'space_closed'
  | 'space_expired'
  | 'space_paused'
  | 'requester_access_denied'
  | 'item_deleted'
  | 'missing_file_metadata'
  | 'unpublished'
  | 'owner_access_denied'
  | 'stored_unavailable'
  | 'organizer_offline'
  | 'owner_offline'
  | 'verification_pending'
  | 'verification_failed'
  | 'available';

export interface FileStatusLimits {
  readonly protocolVersion: 1;
  readonly maxFrameBytes: 32768;
  readonly maxControlFrameBytes: 512;
  readonly maxInvalidateFrameBytes: 8192;
  readonly maxReportItemsPerFrame: 128;
  readonly maxEntriesPerFrame: 200;
  readonly maxRemovedIdsPerFrame: 200;
  readonly maxSubscriberQueueFrames: 64;
  readonly maxSubscriberQueueBytes: 524288;
  readonly transportHighWaterBytes: 262144;
  readonly maxGuestPendingDeltas: 64;
  readonly maxSnapshotResyncRetries: 3;
  readonly maxSnapshotPages: 1000;
  readonly maxConcurrentOwnerVerifications: 4;
  readonly maxTotalSnapshotEntries: 20000;
  readonly maxTimestampMs: 9007199254740991;
}

export const FILE_STATUS_LIMITS: FileStatusLimits;

export const FILE_STATUS_TYPES: Readonly<{
  SUBSCRIBE: 'SPACE_FILE_STATUS_SUBSCRIBE';
  SESSION: 'SPACE_FILE_STATUS_SESSION';
  REPORT: 'SPACE_FILE_STATUS_REPORT';
  INVALIDATE: 'SPACE_FILE_STATUS_INVALIDATE';
  SNAPSHOT: 'SPACE_FILE_STATUS_SNAPSHOT';
  DELTA: 'SPACE_FILE_STATUS_DELTA';
}>;

export const FORBIDDEN_PUBLIC_FIELDS: readonly string[];

export interface FileStatusSubscribeFrame {
  type: 'SPACE_FILE_STATUS_SUBSCRIBE';
  file_status_version: 1;
  access_generation: string;
}

export interface FileStatusSessionFrame {
  type: 'SPACE_FILE_STATUS_SESSION';
  file_status_version: 1;
  space_id: string;
  access_generation: string;
  check_session_id: string;
}

export interface FileStatusReportItem {
  item_id: string;
  content_version: string;
  check_sequence: string;
  health: SpaceBindingHealth;
  checked_at_ms: number;
  binding_fingerprint?: string;
}

export interface FileStatusReportFrame {
  type: 'SPACE_FILE_STATUS_REPORT';
  file_status_version: 1;
  space_id: string;
  access_generation: string;
  check_session_id: string;
  reports: FileStatusReportItem[];
}

export interface FileStatusInvalidateItem {
  item_id: string;
  min_check_sequence: string;
}

export interface FileStatusInvalidateFrame {
  type: 'SPACE_FILE_STATUS_INVALIDATE';
  file_status_version: 1;
  space_id: string;
  access_generation: string;
  check_session_id: string;
  items: FileStatusInvalidateItem[];
}

export interface FileStatusPublicEntry {
  item_id: string;
  content_version: string;
  effective_availability: SpaceFileAvailability;
  verification_state: SpaceFileVerificationState;
  reason: SpaceFileAvailabilityReason;
  failed_health?: Exclude<SpaceBindingHealth, 'available'>;
}

export interface FileStatusSnapshotFrame {
  type: 'SPACE_FILE_STATUS_SNAPSHOT';
  file_status_version: 1;
  space_id: string;
  access_generation: string;
  snapshot_id: string;
  status_seq: string;
  page_index: number;
  total_pages: number;
  entries: FileStatusPublicEntry[];
}

export interface FileStatusDeltaFrame {
  type: 'SPACE_FILE_STATUS_DELTA';
  file_status_version: 1;
  space_id: string;
  access_generation: string;
  base_status_seq: string;
  status_seq: string;
  entries: FileStatusPublicEntry[];
  removed_item_ids: string[];
}

export interface SpaceLiveFileStatus {
  itemId: string;
  contentVersion: string;
  effectiveAvailability: SpaceFileAvailability;
  verificationState: SpaceFileVerificationState;
  failedHealth: Exclude<SpaceBindingHealth, 'available'> | null;
  reason: SpaceFileAvailabilityReason;
  isOriginalVerified: boolean;
  canStartTransfer: false;
}

export type SpaceFileStatusEvent =
  | {
      type: 'snapshot';
      statuses: Record<string, SpaceLiveFileStatus>;
      accessGeneration: string;
      statusSeq: string;
    }
  | {
      type: 'updated';
      changed: SpaceLiveFileStatus[];
      removedItemIds: string[];
      accessGeneration: string;
      statusSeq: string;
    }
  | {
      type: 'cleared';
      reason: SpaceFileAvailabilityReason;
    };

export type FileStatusApplyResult =
  | { kind: 'ignored' }
  | { kind: 'incomplete' }
  | { kind: 'needs_resync' }
  | {
      kind: 'completed';
      event: Exclude<SpaceFileStatusEvent, { type: 'cleared' }>;
    };

export function isFileStatusMessageType(type: unknown): type is string;
export function peekFileStatusMessageType(data: unknown, maxPeekBytes?: number): string | null;
export function parseVersion1(raw: unknown): raw is 1;
export function parseNonNegativeInt(raw: unknown, max: number): number | null;
export function parseCanonicalUInt64(raw: unknown, minimum?: bigint): string | null;
export function parseTimestampMs(raw: unknown): number | null;
export function isValidIdentifier(raw: unknown, maxBytes?: number): raw is string;
export function isValidSha256HexLower(raw: unknown): raw is string;
export function isValidBindingHealth(raw: unknown): raw is SpaceBindingHealth;
export function isValidPublicEntry(entry: unknown): entry is FileStatusPublicEntry;
export function toLiveFileStatus(entry: FileStatusPublicEntry): SpaceLiveFileStatus | null;

export function encodeSubscribeFrame(
  accessGeneration: string,
  maxBytes?: number,
): Uint8Array<ArrayBuffer> | null;
export function decodeSubscribeFrame(
  dataOrObj: unknown,
  maxBytes?: number,
): FileStatusSubscribeFrame | null;

export function encodeSessionFrame(
  frame: Omit<FileStatusSessionFrame, 'type' | 'file_status_version'>,
  maxBytes?: number,
): Uint8Array<ArrayBuffer> | null;
export function decodeSessionFrame(
  dataOrObj: unknown,
  maxBytes?: number,
): FileStatusSessionFrame | null;

export function encodeReportFrame(
  frame: Omit<FileStatusReportFrame, 'type' | 'file_status_version'>,
  maxBytes?: number,
): Uint8Array<ArrayBuffer> | null;
export function decodeReportFrame(
  dataOrObj: unknown,
  maxBytes?: number,
): FileStatusReportFrame | null;

export function encodeInvalidateFrame(
  frame: Omit<FileStatusInvalidateFrame, 'type' | 'file_status_version'>,
  maxBytes?: number,
): Uint8Array<ArrayBuffer> | null;
export function decodeInvalidateFrame(
  dataOrObj: unknown,
  maxBytes?: number,
): FileStatusInvalidateFrame | null;

export function encodeSnapshotFrame(
  frame: Omit<FileStatusSnapshotFrame, 'type' | 'file_status_version'> & {
    type?: 'SPACE_FILE_STATUS_SNAPSHOT';
    file_status_version?: 1;
  },
  maxBytes?: number,
): Uint8Array<ArrayBuffer> | null;
export function decodeSnapshotFrame(
  dataOrObj: unknown,
  maxBytes?: number,
): FileStatusSnapshotFrame | null;

export function encodeDeltaFrame(
  frame: Omit<FileStatusDeltaFrame, 'type' | 'file_status_version'> & {
    type?: 'SPACE_FILE_STATUS_DELTA';
    file_status_version?: 1;
  },
  maxBytes?: number,
): Uint8Array<ArrayBuffer> | null;
export function decodeDeltaFrame(
  dataOrObj: unknown,
  maxBytes?: number,
): FileStatusDeltaFrame | null;

export function packReportFrames(params: {
  spaceId: string;
  accessGeneration: string;
  checkSessionId: string;
  reports: FileStatusReportItem[];
  maxFrameBytes?: number;
}): Array<Uint8Array<ArrayBuffer>> | null;

export function packInvalidateFrames(params: {
  spaceId: string;
  accessGeneration: string;
  checkSessionId: string;
  items: FileStatusInvalidateItem[];
  maxFrameBytes?: number;
}): Array<Uint8Array<ArrayBuffer>> | null;

export function computeSnapshotPageRanges(params: {
  spaceId: string;
  accessGeneration: string;
  snapshotId: string;
  statusSeq: string;
  entries: FileStatusPublicEntry[];
  maxFrameBytes?: number;
}): Array<{ start: number; end: number }> | null;

export function buildDeltaFrames(params: {
  spaceId: string;
  accessGeneration: string;
  startSeq: string;
  entries: FileStatusPublicEntry[];
  removedItemIds: string[];
  maxFrameBytes?: number;
}): { frames: Array<Uint8Array<ArrayBuffer>>; endSeq: string } | null;

export function runBoundedVerifications<Item, Result>(
  items: Item[],
  maxConcurrency: number | undefined,
  operation: (item: Item, index: number) => Promise<Result>,
  signal?: AbortSignal,
): Promise<Result[]>;

export interface FileStatusClientStore {
  beginGeneration(generation: string, versionsObj?: Record<string, string>): SpaceFileStatusEvent | null;
  reset(reason?: SpaceFileAvailabilityReason): SpaceFileStatusEvent | null;
  discardForResync(): void;
  applySnapshotPage(rawFrame: unknown): FileStatusApplyResult;
  applyDelta(rawFrame: unknown): FileStatusApplyResult;
  status(itemId: string, expectedContentVersion?: string): SpaceLiveFileStatus | null;
  allStatuses(): Record<string, SpaceLiveFileStatus>;
  state(): {
    organizerOnline: boolean;
    activeGeneration: string | null;
    lastSnapshotId: string;
    appliedStatusSeq: string | null;
    hasCompleteSnapshot: boolean;
    pendingDeltaCount: number;
    hasDraft: boolean;
  };
}

export function createFileStatusClientStore(expectedSpaceId: string): FileStatusClientStore;

export interface FileStatusGuestOptions {
  spaceId: string;
  current: () => boolean;
  sendControl: (frame: Uint8Array<ArrayBuffer>) => boolean | void;
  getMaxMessageSize?: () => number | undefined;
  onEvent?: (event: SpaceFileStatusEvent) => void;
  onSession?: (frame: FileStatusSessionFrame, changed: boolean) => void;
  onSnapshot?: (event: Extract<SpaceFileStatusEvent, { type: 'snapshot' }>) => void;
  onDelta?: (event: Extract<SpaceFileStatusEvent, { type: 'updated' }>) => void;
  disabled?: boolean;
}

export interface FileStatusGuestHandle {
  sync(catalog: import('./space-catalog.js').SpaceCatalog): boolean;
  receiveFrame(data: unknown): boolean;
  close(reason?: SpaceFileAvailabilityReason): void;
  fileStatus(itemId: string, expectedContentVersion?: string): SpaceLiveFileStatus | null;
  allFileStatuses(): Record<string, SpaceLiveFileStatus>;
  subscribed(): boolean;
  currentCheckSessionId(): string | null;
  activeGeneration(): string | null;
  debugState(): {
    closed: boolean;
    subscribed: boolean;
    activeGeneration: string | null;
    checkSessionId: string | null;
    resyncRetries: number;
    organizerOnline: boolean;
    lastSnapshotId: string;
    appliedStatusSeq: string | null;
    hasCompleteSnapshot: boolean;
    pendingDeltaCount: number;
    hasDraft: boolean;
  };
}

export function createFileStatusGuest(options: FileStatusGuestOptions): FileStatusGuestHandle;
