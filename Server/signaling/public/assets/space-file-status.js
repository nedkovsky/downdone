// Portable live file availability protocol v1, strict validation, byte-budgeted
// pagination, bounded owner verification runner, and subscriber state machine.
// Shared by the web guest (observer-only) and Windows guest/host channels.

export const FILE_STATUS_LIMITS = Object.freeze({
  protocolVersion: 1,
  maxFrameBytes: 32768,
  maxControlFrameBytes: 512,
  maxInvalidateFrameBytes: 8192,
  maxReportItemsPerFrame: 128,
  maxEntriesPerFrame: 200,
  maxRemovedIdsPerFrame: 200,
  maxSubscriberQueueFrames: 64,
  maxSubscriberQueueBytes: 524288,
  transportHighWaterBytes: 262144,
  maxGuestPendingDeltas: 64,
  maxSnapshotResyncRetries: 3,
  maxSnapshotPages: 1000,
  maxConcurrentOwnerVerifications: 4,
  maxTotalSnapshotEntries: 20000,
  maxTimestampMs: 9007199254740991,
});

export const FILE_STATUS_TYPES = Object.freeze({
  SUBSCRIBE: 'SPACE_FILE_STATUS_SUBSCRIBE',
  SESSION: 'SPACE_FILE_STATUS_SESSION',
  REPORT: 'SPACE_FILE_STATUS_REPORT',
  INVALIDATE: 'SPACE_FILE_STATUS_INVALIDATE',
  SNAPSHOT: 'SPACE_FILE_STATUS_SNAPSHOT',
  DELTA: 'SPACE_FILE_STATUS_DELTA',
});

export const FORBIDDEN_PUBLIC_FIELDS = Object.freeze([
  'local_path',
  'volume_identifier',
  'volume_name',
  'bookmark_b64',
  'binding_fingerprint',
  'owner_device_id',
  'role',
  'display_name',
  'check_session_id',
  'check_sequence',
  'checked_at_ms',
  'can_request_download',
  'secrets',
  'pin',
]);

const UINT64_MAX = 18446744073709551615n;
const UINT64_RE = /^(0|[1-9]\d{0,19})$/;
const SHA256_LOWER_RE = /^[0-9a-f]{64}$/;
const CONTROL_OR_PIPE_RE = /[|\x00-\x1f\x7f]/;

const HEALTH_VALUES = new Set([
  'available',
  'volume_disconnected',
  'file_moved',
  'version_changed',
  'access_denied',
]);

const AVAILABILITY_VALUES = new Set([
  'available',
  'owner_offline',
  'organizer_offline',
  'volume_disconnected',
  'file_moved',
  'version_changed',
  'access_denied',
  'unpublished',
]);

const VERIFICATION_STATES = new Set([
  'not_applicable',
  'pending',
  'verified',
  'failed',
]);

const AVAILABILITY_REASONS = new Set([
  'not_file_item',
  'space_closed',
  'space_expired',
  'space_paused',
  'requester_access_denied',
  'item_deleted',
  'missing_file_metadata',
  'unpublished',
  'owner_access_denied',
  'stored_unavailable',
  'organizer_offline',
  'owner_offline',
  'verification_pending',
  'verification_failed',
  'available',
]);

const SUBSCRIBE_KEYS = new Set(['type', 'file_status_version', 'access_generation']);
const SESSION_KEYS = new Set([
  'type', 'file_status_version', 'space_id', 'access_generation', 'check_session_id',
]);
const REPORT_KEYS = new Set([
  'type', 'file_status_version', 'space_id', 'access_generation', 'check_session_id', 'reports',
]);
const REPORT_ITEM_KEYS = new Set([
  'item_id', 'content_version', 'check_sequence', 'health', 'checked_at_ms', 'binding_fingerprint',
]);
const INVALIDATE_KEYS = new Set([
  'type', 'file_status_version', 'space_id', 'access_generation', 'check_session_id', 'items',
]);
const INVALIDATE_ITEM_KEYS = new Set(['item_id', 'min_check_sequence']);
const SNAPSHOT_KEYS = new Set([
  'type', 'file_status_version', 'space_id', 'access_generation',
  'snapshot_id', 'status_seq', 'page_index', 'total_pages', 'entries',
]);
const DELTA_KEYS = new Set([
  'type', 'file_status_version', 'space_id', 'access_generation',
  'base_status_seq', 'status_seq', 'entries', 'removed_item_ids',
]);
const PUBLIC_ENTRY_KEYS = new Set([
  'item_id', 'content_version', 'effective_availability',
  'verification_state', 'reason', 'failed_health',
]);

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const hasOwn = Object.prototype.hasOwnProperty;

function toUint8Array(data) {
  if (data instanceof Uint8Array) return data;
  if (data instanceof ArrayBuffer) return new Uint8Array(data);
  if (ArrayBuffer.isView(data)) {
    return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
  }
  return null;
}

function isPlainObject(value) {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return false;
  if (ArrayBuffer.isView(value) || value instanceof ArrayBuffer) return false;
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

function hasExactKeys(obj, allowed) {
  const keys = Object.keys(obj);
  if (keys.length !== allowed.size) return false;
  for (let i = 0; i < keys.length; i += 1) {
    if (!allowed.has(keys[i])) return false;
  }
  return true;
}

function hasSubsetKeys(obj, allowed) {
  const keys = Object.keys(obj);
  for (let i = 0; i < keys.length; i += 1) {
    if (!allowed.has(keys[i])) return false;
  }
  return true;
}

function firstNonWhitespaceByte(bytes) {
  for (let i = 0; i < bytes.length; i += 1) {
    const b = bytes[i];
    if (b === 9 || b === 10 || b === 13 || b === 32) continue;
    return b;
  }
  return -1;
}

function decodeJSONObject(data, maxBytes) {
  const bytes = toUint8Array(data);
  if (!bytes || bytes.byteLength === 0 || bytes.byteLength > maxBytes) return null;
  if (firstNonWhitespaceByte(bytes) !== 0x7b) return null;
  for (let i = 0; i < bytes.byteLength; i += 1) {
    if (bytes[i] === 0) return null;
  }
  let text;
  try { text = decoder.decode(bytes); } catch { return null; }
  let parsed;
  try { parsed = JSON.parse(text); } catch { return null; }
  return isPlainObject(parsed) ? parsed : null;
}

function encodeJSONObject(obj, maxBytes) {
  let bytes;
  try { bytes = encoder.encode(JSON.stringify(obj)); } catch { return null; }
  if (bytes.byteLength === 0 || bytes.byteLength > maxBytes) return null;
  return bytes;
}

export function isFileStatusMessageType(type) {
  return typeof type === 'string' && type.startsWith('SPACE_FILE_STATUS_');
}

/**
 * Inspect only the top-level JSON `type` field without substring matching,
 * so catalog notes containing `"SPACE_FILE_STATUS_*"` text are never intercepted.
 */
export function peekFileStatusMessageType(data, maxPeekBytes = 262144) {
  const bytes = toUint8Array(data);
  if (!bytes || bytes.byteLength === 0 || bytes.byteLength > maxPeekBytes) return null;
  if (firstNonWhitespaceByte(bytes) !== 0x7b) return null;
  for (let i = 0; i < bytes.byteLength; i += 1) {
    if (bytes[i] === 0) return null;
  }
  let text;
  try { text = decoder.decode(bytes); } catch { return null; }
  let parsed;
  try { parsed = JSON.parse(text); } catch { return null; }
  if (!isPlainObject(parsed) || !hasOwn.call(parsed, 'type')) return null;
  return isFileStatusMessageType(parsed.type) ? parsed.type : null;
}

export function parseVersion1(raw) {
  return typeof raw === 'number' && Number.isSafeInteger(raw) && raw === FILE_STATUS_LIMITS.protocolVersion;
}

export function parseNonNegativeInt(raw, max) {
  return typeof raw === 'number' && Number.isSafeInteger(raw) && raw >= 0 && raw <= max ? raw : null;
}

export function parseCanonicalUInt64(raw, minimum = 0n) {
  if (typeof raw !== 'string' || !UINT64_RE.test(raw)) return null;
  let value;
  try { value = BigInt(raw); } catch { return null; }
  if (value < minimum || value > UINT64_MAX) return null;
  return value.toString() === raw ? raw : null;
}

export function parseTimestampMs(raw) {
  return typeof raw === 'number' && Number.isSafeInteger(raw) &&
    raw >= 0 && raw <= FILE_STATUS_LIMITS.maxTimestampMs ? raw : null;
}

export function isValidIdentifier(raw, maxBytes = 128) {
  if (typeof raw !== 'string' || raw.trim().length === 0) return false;
  if (CONTROL_OR_PIPE_RE.test(raw)) return false;
  return encoder.encode(raw).byteLength <= maxBytes;
}

export function isValidSha256HexLower(raw) {
  return typeof raw === 'string' && SHA256_LOWER_RE.test(raw);
}

export function isValidBindingHealth(raw) {
  return typeof raw === 'string' && HEALTH_VALUES.has(raw);
}

export function isValidPublicEntry(entry) {
  if (!isPlainObject(entry) || !hasSubsetKeys(entry, PUBLIC_ENTRY_KEYS)) return false;
  const { item_id: itemId, content_version: cv, effective_availability: eff,
    verification_state: state, reason } = entry;
  if (typeof itemId !== 'string' || !isValidIdentifier(itemId)) return false;
  if (typeof cv !== 'string') return false;
  if (typeof eff !== 'string' || !AVAILABILITY_VALUES.has(eff)) return false;
  if (typeof state !== 'string' || !VERIFICATION_STATES.has(state)) return false;
  if (typeof reason !== 'string' || !AVAILABILITY_REASONS.has(reason)) return false;

  let failedHealth = null;
  if (hasOwn.call(entry, 'failed_health') && entry.failed_health !== null && entry.failed_health !== undefined) {
    if (!isValidBindingHealth(entry.failed_health)) return false;
    failedHealth = entry.failed_health;
  }

  if (reason === 'missing_file_metadata') {
    if (cv !== '' && !isValidIdentifier(cv, 256)) return false;
  } else if (!isValidIdentifier(cv, 256)) {
    return false;
  }

  switch (reason) {
    case 'not_file_item':
      return false;
    case 'space_closed':
    case 'space_expired':
    case 'space_paused':
    case 'requester_access_denied':
    case 'owner_access_denied':
      return eff === 'access_denied' && state === 'not_applicable' && failedHealth === null;
    case 'item_deleted':
    case 'missing_file_metadata':
    case 'unpublished':
      return eff === 'unpublished' && state === 'not_applicable' && failedHealth === null;
    case 'stored_unavailable':
      return eff !== 'available' && state === 'not_applicable' && failedHealth === null;
    case 'organizer_offline':
      return eff === 'organizer_offline' && state === 'not_applicable' && failedHealth === null;
    case 'owner_offline':
      return eff === 'owner_offline' && state === 'not_applicable' && failedHealth === null;
    case 'verification_pending':
      return eff === 'owner_offline' && state === 'pending' && failedHealth === null;
    case 'verification_failed':
      return failedHealth !== null && failedHealth !== 'available' &&
        state === 'failed' && eff === failedHealth;
    case 'available':
      return eff === 'available' && state === 'verified' && failedHealth === null;
    default:
      return false;
  }
}

function normalizePublicEntry(entry) {
  if (!isValidPublicEntry(entry)) return null;
  const out = {
    item_id: entry.item_id,
    content_version: entry.content_version,
    effective_availability: entry.effective_availability,
    verification_state: entry.verification_state,
    reason: entry.reason,
  };
  if (entry.verification_state === 'failed' && typeof entry.failed_health === 'string') {
    out.failed_health = entry.failed_health;
  }
  return out;
}

export function toLiveFileStatus(entry) {
  const norm = normalizePublicEntry(entry);
  if (!norm) return null;
  const isOriginalVerified =
    norm.effective_availability === 'available' &&
    norm.verification_state === 'verified' &&
    norm.reason === 'available';
  return {
    itemId: norm.item_id,
    contentVersion: norm.content_version,
    effectiveAvailability: norm.effective_availability,
    verificationState: norm.verification_state,
    failedHealth: norm.failed_health ?? null,
    reason: norm.reason,
    isOriginalVerified,
    canStartTransfer: false,
  };
}

// ---------------------------------------------------------------------------
// Frame Codecs
// ---------------------------------------------------------------------------

export function encodeSubscribeFrame(accessGeneration, maxBytes = FILE_STATUS_LIMITS.maxControlFrameBytes) {
  const gen = parseCanonicalUInt64(accessGeneration);
  if (gen === null) return null;
  const limit = Math.min(FILE_STATUS_LIMITS.maxControlFrameBytes, maxBytes);
  return encodeJSONObject({
    type: FILE_STATUS_TYPES.SUBSCRIBE,
    file_status_version: FILE_STATUS_LIMITS.protocolVersion,
    access_generation: gen,
  }, limit);
}

export function decodeSubscribeFrame(dataOrObj, maxBytes = FILE_STATUS_LIMITS.maxControlFrameBytes) {
  const obj = isPlainObject(dataOrObj)
    ? dataOrObj
    : decodeJSONObject(dataOrObj, Math.min(FILE_STATUS_LIMITS.maxControlFrameBytes, maxBytes));
  if (!obj || !hasExactKeys(obj, SUBSCRIBE_KEYS)) return null;
  if (obj.type !== FILE_STATUS_TYPES.SUBSCRIBE || !parseVersion1(obj.file_status_version)) return null;
  const gen = parseCanonicalUInt64(obj.access_generation);
  if (gen === null) return null;
  return {
    type: FILE_STATUS_TYPES.SUBSCRIBE,
    file_status_version: 1,
    access_generation: gen,
  };
}

export function encodeSessionFrame(
  { space_id: spaceId, access_generation: accessGeneration, check_session_id: checkSessionId },
  maxBytes = FILE_STATUS_LIMITS.maxControlFrameBytes,
) {
  const gen = parseCanonicalUInt64(accessGeneration);
  if (!isValidIdentifier(spaceId) || !isValidIdentifier(checkSessionId) || gen === null) return null;
  const limit = Math.min(FILE_STATUS_LIMITS.maxControlFrameBytes, maxBytes);
  return encodeJSONObject({
    type: FILE_STATUS_TYPES.SESSION,
    file_status_version: FILE_STATUS_LIMITS.protocolVersion,
    space_id: spaceId,
    access_generation: gen,
    check_session_id: checkSessionId,
  }, limit);
}

export function decodeSessionFrame(dataOrObj, maxBytes = FILE_STATUS_LIMITS.maxControlFrameBytes) {
  const obj = isPlainObject(dataOrObj)
    ? dataOrObj
    : decodeJSONObject(dataOrObj, Math.min(FILE_STATUS_LIMITS.maxControlFrameBytes, maxBytes));
  if (!obj || !hasExactKeys(obj, SESSION_KEYS)) return null;
  if (obj.type !== FILE_STATUS_TYPES.SESSION || !parseVersion1(obj.file_status_version)) return null;
  const gen = parseCanonicalUInt64(obj.access_generation);
  if (!isValidIdentifier(obj.space_id) || gen === null || !isValidIdentifier(obj.check_session_id)) {
    return null;
  }
  return {
    type: FILE_STATUS_TYPES.SESSION,
    file_status_version: 1,
    space_id: obj.space_id,
    access_generation: gen,
    check_session_id: obj.check_session_id,
  };
}

function normalizeReportItem(raw) {
  if (!isPlainObject(raw) || !hasSubsetKeys(raw, REPORT_ITEM_KEYS)) return null;
  if (!hasOwn.call(raw, 'item_id') || !hasOwn.call(raw, 'content_version') ||
      !hasOwn.call(raw, 'check_sequence') || !hasOwn.call(raw, 'health') ||
      !hasOwn.call(raw, 'checked_at_ms')) {
    return null;
  }
  const itemId = raw.item_id;
  const contentVersion = raw.content_version;
  const checkSeq = parseCanonicalUInt64(raw.check_sequence, 1n);
  const health = raw.health;
  const checkedAtMs = parseTimestampMs(raw.checked_at_ms);
  if (!isValidIdentifier(itemId) || !isValidIdentifier(contentVersion, 256) ||
      checkSeq === null || !isValidBindingHealth(health) || checkedAtMs === null) {
    return null;
  }
  const out = {
    item_id: itemId,
    content_version: contentVersion,
    check_sequence: checkSeq,
    health,
    checked_at_ms: checkedAtMs,
  };
  if (hasOwn.call(raw, 'binding_fingerprint') && raw.binding_fingerprint !== null &&
      raw.binding_fingerprint !== undefined) {
    if (!isValidSha256HexLower(raw.binding_fingerprint)) return null;
    out.binding_fingerprint = raw.binding_fingerprint;
  }
  return out;
}

export function encodeReportFrame(
  { space_id: spaceId, access_generation: accessGeneration, check_session_id: checkSessionId, reports },
  maxBytes = FILE_STATUS_LIMITS.maxFrameBytes,
) {
  const gen = parseCanonicalUInt64(accessGeneration);
  if (!isValidIdentifier(spaceId) || !isValidIdentifier(checkSessionId) || gen === null) return null;
  if (!Array.isArray(reports) || reports.length === 0 ||
      reports.length > FILE_STATUS_LIMITS.maxReportItemsPerFrame) {
    return null;
  }
  const encoded = [];
  for (let i = 0; i < reports.length; i += 1) {
    const item = normalizeReportItem(reports[i]);
    if (!item) return null;
    encoded.push(item);
  }
  const limit = Math.min(FILE_STATUS_LIMITS.maxFrameBytes, maxBytes);
  return encodeJSONObject({
    type: FILE_STATUS_TYPES.REPORT,
    file_status_version: FILE_STATUS_LIMITS.protocolVersion,
    space_id: spaceId,
    access_generation: gen,
    check_session_id: checkSessionId,
    reports: encoded,
  }, limit);
}

export function decodeReportFrame(dataOrObj, maxBytes = FILE_STATUS_LIMITS.maxFrameBytes) {
  const obj = isPlainObject(dataOrObj)
    ? dataOrObj
    : decodeJSONObject(dataOrObj, Math.min(FILE_STATUS_LIMITS.maxFrameBytes, maxBytes));
  if (!obj || !hasExactKeys(obj, REPORT_KEYS)) return null;
  if (obj.type !== FILE_STATUS_TYPES.REPORT || !parseVersion1(obj.file_status_version)) return null;
  const gen = parseCanonicalUInt64(obj.access_generation);
  if (!isValidIdentifier(obj.space_id) || gen === null || !isValidIdentifier(obj.check_session_id)) {
    return null;
  }
  if (!Array.isArray(obj.reports) || obj.reports.length === 0 ||
      obj.reports.length > FILE_STATUS_LIMITS.maxReportItemsPerFrame) {
    return null;
  }
  const reports = [];
  for (let i = 0; i < obj.reports.length; i += 1) {
    const item = normalizeReportItem(obj.reports[i]);
    if (!item) return null;
    reports.push(item);
  }
  return {
    type: FILE_STATUS_TYPES.REPORT,
    file_status_version: 1,
    space_id: obj.space_id,
    access_generation: gen,
    check_session_id: obj.check_session_id,
    reports,
  };
}

function normalizeInvalidateItem(raw) {
  if (!isPlainObject(raw) || !hasExactKeys(raw, INVALIDATE_ITEM_KEYS)) return null;
  const minSeq = parseCanonicalUInt64(raw.min_check_sequence, 1n);
  if (!isValidIdentifier(raw.item_id) || minSeq === null) return null;
  return { item_id: raw.item_id, min_check_sequence: minSeq };
}

export function encodeInvalidateFrame(
  { space_id: spaceId, access_generation: accessGeneration, check_session_id: checkSessionId, items },
  maxBytes = FILE_STATUS_LIMITS.maxInvalidateFrameBytes,
) {
  const gen = parseCanonicalUInt64(accessGeneration);
  if (!isValidIdentifier(spaceId) || !isValidIdentifier(checkSessionId) || gen === null) return null;
  if (!Array.isArray(items) || items.length === 0 ||
      items.length > FILE_STATUS_LIMITS.maxReportItemsPerFrame) {
    return null;
  }
  const seen = new Set();
  const encoded = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = normalizeInvalidateItem(items[i]);
    if (!item || seen.has(item.item_id)) return null;
    seen.add(item.item_id);
    encoded.push(item);
  }
  const limit = Math.min(FILE_STATUS_LIMITS.maxInvalidateFrameBytes, maxBytes);
  return encodeJSONObject({
    type: FILE_STATUS_TYPES.INVALIDATE,
    file_status_version: FILE_STATUS_LIMITS.protocolVersion,
    space_id: spaceId,
    access_generation: gen,
    check_session_id: checkSessionId,
    items: encoded,
  }, limit);
}

export function decodeInvalidateFrame(dataOrObj, maxBytes = FILE_STATUS_LIMITS.maxInvalidateFrameBytes) {
  const obj = isPlainObject(dataOrObj)
    ? dataOrObj
    : decodeJSONObject(dataOrObj, Math.min(FILE_STATUS_LIMITS.maxInvalidateFrameBytes, maxBytes));
  if (!obj || !hasExactKeys(obj, INVALIDATE_KEYS)) return null;
  if (obj.type !== FILE_STATUS_TYPES.INVALIDATE || !parseVersion1(obj.file_status_version)) return null;
  const gen = parseCanonicalUInt64(obj.access_generation);
  if (!isValidIdentifier(obj.space_id) || gen === null || !isValidIdentifier(obj.check_session_id)) {
    return null;
  }
  if (!Array.isArray(obj.items) || obj.items.length === 0 ||
      obj.items.length > FILE_STATUS_LIMITS.maxReportItemsPerFrame) {
    return null;
  }
  const seen = new Set();
  const items = [];
  for (let i = 0; i < obj.items.length; i += 1) {
    const item = normalizeInvalidateItem(obj.items[i]);
    if (!item || seen.has(item.item_id)) return null;
    seen.add(item.item_id);
    items.push(item);
  }
  return {
    type: FILE_STATUS_TYPES.INVALIDATE,
    file_status_version: 1,
    space_id: obj.space_id,
    access_generation: gen,
    check_session_id: obj.check_session_id,
    items,
  };
}

export function encodeSnapshotFrame(frame, maxBytes = FILE_STATUS_LIMITS.maxFrameBytes) {
  if (!isPlainObject(frame)) return null;
  const gen = parseCanonicalUInt64(frame.access_generation);
  const snapshotId = parseCanonicalUInt64(frame.snapshot_id, 1n);
  const statusSeq = parseCanonicalUInt64(frame.status_seq, 0n);
  const totalPages = parseNonNegativeInt(frame.total_pages, FILE_STATUS_LIMITS.maxSnapshotPages);
  if (!isValidIdentifier(frame.space_id) || gen === null || snapshotId === null || statusSeq === null) {
    return null;
  }
  if (totalPages === null || totalPages < 1) return null;
  const pageIndex = parseNonNegativeInt(frame.page_index, totalPages - 1);
  if (pageIndex === null) return null;
  if (!Array.isArray(frame.entries) || frame.entries.length > FILE_STATUS_LIMITS.maxEntriesPerFrame) {
    return null;
  }
  const seen = new Set();
  const entries = [];
  for (let i = 0; i < frame.entries.length; i += 1) {
    const norm = normalizePublicEntry(frame.entries[i]);
    if (!norm || seen.has(norm.item_id)) return null;
    seen.add(norm.item_id);
    entries.push(norm);
  }
  const limit = Math.min(FILE_STATUS_LIMITS.maxFrameBytes, maxBytes);
  return encodeJSONObject({
    type: FILE_STATUS_TYPES.SNAPSHOT,
    file_status_version: FILE_STATUS_LIMITS.protocolVersion,
    space_id: frame.space_id,
    access_generation: gen,
    snapshot_id: snapshotId,
    status_seq: statusSeq,
    page_index: pageIndex,
    total_pages: totalPages,
    entries,
  }, limit);
}

export function decodeSnapshotFrame(dataOrObj, maxBytes = FILE_STATUS_LIMITS.maxFrameBytes) {
  const obj = isPlainObject(dataOrObj)
    ? dataOrObj
    : decodeJSONObject(dataOrObj, Math.min(FILE_STATUS_LIMITS.maxFrameBytes, maxBytes));
  if (!obj || !hasExactKeys(obj, SNAPSHOT_KEYS)) return null;
  if (obj.type !== FILE_STATUS_TYPES.SNAPSHOT || !parseVersion1(obj.file_status_version)) return null;
  const gen = parseCanonicalUInt64(obj.access_generation);
  const snapshotId = parseCanonicalUInt64(obj.snapshot_id, 1n);
  const statusSeq = parseCanonicalUInt64(obj.status_seq, 0n);
  const totalPages = parseNonNegativeInt(obj.total_pages, FILE_STATUS_LIMITS.maxSnapshotPages);
  if (!isValidIdentifier(obj.space_id) || gen === null || snapshotId === null || statusSeq === null) {
    return null;
  }
  if (totalPages === null || totalPages < 1) return null;
  const pageIndex = parseNonNegativeInt(obj.page_index, totalPages - 1);
  if (pageIndex === null) return null;
  if (!Array.isArray(obj.entries) || obj.entries.length > FILE_STATUS_LIMITS.maxEntriesPerFrame) {
    return null;
  }
  const seen = new Set();
  const entries = [];
  for (let i = 0; i < obj.entries.length; i += 1) {
    const norm = normalizePublicEntry(obj.entries[i]);
    if (!norm || seen.has(norm.item_id)) return null;
    seen.add(norm.item_id);
    entries.push(norm);
  }
  return {
    type: FILE_STATUS_TYPES.SNAPSHOT,
    file_status_version: 1,
    space_id: obj.space_id,
    access_generation: gen,
    snapshot_id: snapshotId,
    status_seq: statusSeq,
    page_index: pageIndex,
    total_pages: totalPages,
    entries,
  };
}

export function encodeDeltaFrame(frame, maxBytes = FILE_STATUS_LIMITS.maxFrameBytes) {
  if (!isPlainObject(frame)) return null;
  const gen = parseCanonicalUInt64(frame.access_generation);
  const baseSeq = parseCanonicalUInt64(frame.base_status_seq, 0n);
  const statusSeq = parseCanonicalUInt64(frame.status_seq, 0n);
  if (!isValidIdentifier(frame.space_id) || gen === null || baseSeq === null || statusSeq === null) {
    return null;
  }
  const baseBig = BigInt(baseSeq);
  if (baseBig >= UINT64_MAX || BigInt(statusSeq) !== baseBig + 1n) return null;
  if (!Array.isArray(frame.entries) || !Array.isArray(frame.removed_item_ids)) return null;
  if (frame.entries.length > FILE_STATUS_LIMITS.maxEntriesPerFrame ||
      frame.removed_item_ids.length > FILE_STATUS_LIMITS.maxRemovedIdsPerFrame ||
      (frame.entries.length === 0 && frame.removed_item_ids.length === 0)) {
    return null;
  }
  const seenEntries = new Set();
  const entries = [];
  for (let i = 0; i < frame.entries.length; i += 1) {
    const norm = normalizePublicEntry(frame.entries[i]);
    if (!norm || seenEntries.has(norm.item_id)) return null;
    seenEntries.add(norm.item_id);
    entries.push(norm);
  }
  const seenRemoved = new Set();
  for (let i = 0; i < frame.removed_item_ids.length; i += 1) {
    const id = frame.removed_item_ids[i];
    if (!isValidIdentifier(id) || seenEntries.has(id) || seenRemoved.has(id)) return null;
    seenRemoved.add(id);
  }
  const limit = Math.min(FILE_STATUS_LIMITS.maxFrameBytes, maxBytes);
  return encodeJSONObject({
    type: FILE_STATUS_TYPES.DELTA,
    file_status_version: FILE_STATUS_LIMITS.protocolVersion,
    space_id: frame.space_id,
    access_generation: gen,
    base_status_seq: baseSeq,
    status_seq: statusSeq,
    entries,
    removed_item_ids: frame.removed_item_ids.slice(),
  }, limit);
}

export function decodeDeltaFrame(dataOrObj, maxBytes = FILE_STATUS_LIMITS.maxFrameBytes) {
  const obj = isPlainObject(dataOrObj)
    ? dataOrObj
    : decodeJSONObject(dataOrObj, Math.min(FILE_STATUS_LIMITS.maxFrameBytes, maxBytes));
  if (!obj || !hasExactKeys(obj, DELTA_KEYS)) return null;
  if (obj.type !== FILE_STATUS_TYPES.DELTA || !parseVersion1(obj.file_status_version)) return null;
  const gen = parseCanonicalUInt64(obj.access_generation);
  const baseSeq = parseCanonicalUInt64(obj.base_status_seq, 0n);
  const statusSeq = parseCanonicalUInt64(obj.status_seq, 0n);
  if (!isValidIdentifier(obj.space_id) || gen === null || baseSeq === null || statusSeq === null) {
    return null;
  }
  const baseBig = BigInt(baseSeq);
  if (baseBig >= UINT64_MAX || BigInt(statusSeq) !== baseBig + 1n) return null;
  if (!Array.isArray(obj.entries) || !Array.isArray(obj.removed_item_ids)) return null;
  if (obj.entries.length > FILE_STATUS_LIMITS.maxEntriesPerFrame ||
      obj.removed_item_ids.length > FILE_STATUS_LIMITS.maxRemovedIdsPerFrame ||
      (obj.entries.length === 0 && obj.removed_item_ids.length === 0)) {
    return null;
  }
  const seenEntries = new Set();
  const entries = [];
  for (let i = 0; i < obj.entries.length; i += 1) {
    const norm = normalizePublicEntry(obj.entries[i]);
    if (!norm || seenEntries.has(norm.item_id)) return null;
    seenEntries.add(norm.item_id);
    entries.push(norm);
  }
  const seenRemoved = new Set();
  const removedItemIds = [];
  for (let i = 0; i < obj.removed_item_ids.length; i += 1) {
    const id = obj.removed_item_ids[i];
    if (!isValidIdentifier(id) || seenEntries.has(id) || seenRemoved.has(id)) return null;
    seenRemoved.add(id);
    removedItemIds.push(id);
  }
  return {
    type: FILE_STATUS_TYPES.DELTA,
    file_status_version: 1,
    space_id: obj.space_id,
    access_generation: gen,
    base_status_seq: baseSeq,
    status_seq: statusSeq,
    entries,
    removed_item_ids: removedItemIds,
  };
}

// ---------------------------------------------------------------------------
// Byte-Budgeted Packing & Pagination
// ---------------------------------------------------------------------------

export function packReportFrames({
  spaceId,
  accessGeneration,
  checkSessionId,
  reports,
  maxFrameBytes = FILE_STATUS_LIMITS.maxFrameBytes,
}) {
  const gen = parseCanonicalUInt64(accessGeneration);
  if (!isValidIdentifier(spaceId) || !isValidIdentifier(checkSessionId) || gen === null) return null;
  if (!Array.isArray(reports)) return null;
  if (reports.length === 0) return [];
  const limit = Math.min(FILE_STATUS_LIMITS.maxFrameBytes, maxFrameBytes);
  const baseOverhead = encodeJSONObject({
    type: FILE_STATUS_TYPES.REPORT,
    file_status_version: FILE_STATUS_LIMITS.protocolVersion,
    space_id: spaceId,
    access_generation: gen,
    check_session_id: checkSessionId,
    reports: [],
  }, limit)?.byteLength;
  if (baseOverhead === undefined) return null;

  const frames = [];
  let idx = 0;
  while (idx < reports.length) {
    const batch = [];
    let batchBytes = 0;
    while (idx < reports.length && batch.length < FILE_STATUS_LIMITS.maxReportItemsPerFrame) {
      const item = normalizeReportItem(reports[idx]);
      if (!item) return null;
      const rowBytes = encoder.encode(JSON.stringify(item)).byteLength;
      const comma = batch.length === 0 ? 0 : 1;
      if (baseOverhead + batchBytes + comma + rowBytes > limit) {
        if (batch.length === 0) return null;
        break;
      }
      batch.push(item);
      batchBytes += comma + rowBytes;
      idx += 1;
    }
    const frame = encodeReportFrame({
      space_id: spaceId,
      access_generation: gen,
      check_session_id: checkSessionId,
      reports: batch,
    }, limit);
    if (!frame) return null;
    frames.push(frame);
  }
  return frames;
}

export function packInvalidateFrames({
  spaceId,
  accessGeneration,
  checkSessionId,
  items,
  maxFrameBytes = FILE_STATUS_LIMITS.maxInvalidateFrameBytes,
}) {
  const gen = parseCanonicalUInt64(accessGeneration);
  if (!isValidIdentifier(spaceId) || !isValidIdentifier(checkSessionId) || gen === null) return null;
  if (!Array.isArray(items)) return null;
  if (items.length === 0) return [];
  const limit = Math.min(FILE_STATUS_LIMITS.maxInvalidateFrameBytes, maxFrameBytes);
  const baseOverhead = encodeJSONObject({
    type: FILE_STATUS_TYPES.INVALIDATE,
    file_status_version: FILE_STATUS_LIMITS.protocolVersion,
    space_id: spaceId,
    access_generation: gen,
    check_session_id: checkSessionId,
    items: [],
  }, limit)?.byteLength;
  if (baseOverhead === undefined) return null;

  const frames = [];
  let idx = 0;
  while (idx < items.length) {
    const batch = [];
    const seen = new Set();
    let batchBytes = 0;
    while (idx < items.length && batch.length < FILE_STATUS_LIMITS.maxReportItemsPerFrame) {
      const item = normalizeInvalidateItem(items[idx]);
      if (!item) return null;
      // Split into next frame if duplicate item_id appears within the same batch
      if (seen.has(item.item_id)) {
        if (batch.length === 0) return null;
        break;
      }
      const rowBytes = encoder.encode(JSON.stringify(item)).byteLength;
      const comma = batch.length === 0 ? 0 : 1;
      if (baseOverhead + batchBytes + comma + rowBytes > limit) {
        if (batch.length === 0) return null;
        break;
      }
      batch.push(item);
      seen.add(item.item_id);
      batchBytes += comma + rowBytes;
      idx += 1;
    }
    const frame = encodeInvalidateFrame({
      space_id: spaceId,
      access_generation: gen,
      check_session_id: checkSessionId,
      items: batch,
    }, limit);
    if (!frame) return null;
    frames.push(frame);
  }
  return frames;
}

export function computeSnapshotPageRanges({
  spaceId,
  accessGeneration,
  snapshotId,
  statusSeq,
  entries,
  maxFrameBytes = FILE_STATUS_LIMITS.maxFrameBytes,
}) {
  const gen = parseCanonicalUInt64(accessGeneration);
  const snapId = parseCanonicalUInt64(snapshotId, 1n);
  const seq = parseCanonicalUInt64(statusSeq, 0n);
  if (!isValidIdentifier(spaceId) || gen === null || snapId === null || seq === null) return null;
  if (!Array.isArray(entries) || entries.length > FILE_STATUS_LIMITS.maxTotalSnapshotEntries) {
    return null;
  }
  if (entries.length === 0) return [{ start: 0, end: 0 }];
  const limit = Math.min(FILE_STATUS_LIMITS.maxFrameBytes, maxFrameBytes);
  // Reserve worst-case digits for page_index and total_pages (max 1000).
  const baseOverhead = encodeJSONObject({
    type: FILE_STATUS_TYPES.SNAPSHOT,
    file_status_version: FILE_STATUS_LIMITS.protocolVersion,
    space_id: spaceId,
    access_generation: gen,
    snapshot_id: snapId,
    status_seq: seq,
    page_index: 999,
    total_pages: 1000,
    entries: [],
  }, limit)?.byteLength;
  if (baseOverhead === undefined) return null;

  const ranges = [];
  let cursor = 0;
  while (cursor < entries.length) {
    const start = cursor;
    let used = baseOverhead;
    let count = 0;
    while (cursor < entries.length && count < FILE_STATUS_LIMITS.maxEntriesPerFrame) {
      const norm = normalizePublicEntry(entries[cursor]);
      if (!norm) return null;
      const rowBytes = encoder.encode(JSON.stringify(norm)).byteLength;
      const comma = count === 0 ? 0 : 1;
      if (used + comma + rowBytes > limit) {
        if (count === 0) return null;
        break;
      }
      used += comma + rowBytes;
      cursor += 1;
      count += 1;
    }
    ranges.push({ start, end: cursor });
    if (ranges.length > FILE_STATUS_LIMITS.maxSnapshotPages) return null;
  }
  return ranges;
}

export function buildDeltaFrames({
  spaceId,
  accessGeneration,
  startSeq,
  entries,
  removedItemIds,
  maxFrameBytes = FILE_STATUS_LIMITS.maxFrameBytes,
}) {
  const gen = parseCanonicalUInt64(accessGeneration);
  const initialSeq = parseCanonicalUInt64(startSeq, 0n);
  if (!isValidIdentifier(spaceId) || gen === null || initialSeq === null) return null;
  if (!Array.isArray(entries) || !Array.isArray(removedItemIds)) return null;
  if (entries.length === 0 && removedItemIds.length === 0) {
    return { frames: [], endSeq: initialSeq };
  }
  const limit = Math.min(FILE_STATUS_LIMITS.maxFrameBytes, maxFrameBytes);
  const frames = [];
  let currentBig = BigInt(initialSeq);
  let entryIdx = 0;
  let remIdx = 0;

  while (entryIdx < entries.length || remIdx < removedItemIds.length) {
    if (currentBig >= UINT64_MAX) return null;
    const nextBig = currentBig + 1n;
    const baseSeq = currentBig.toString();
    const nextSeq = nextBig.toString();
    const baseOverhead = encodeJSONObject({
      type: FILE_STATUS_TYPES.DELTA,
      file_status_version: FILE_STATUS_LIMITS.protocolVersion,
      space_id: spaceId,
      access_generation: gen,
      base_status_seq: baseSeq,
      status_seq: nextSeq,
      entries: [],
      removed_item_ids: [],
    }, limit)?.byteLength;
    if (baseOverhead === undefined) return null;

    let used = baseOverhead;
    const batchEntries = [];
    const batchRemoved = [];
    const entryIds = new Set();

    while (entryIdx < entries.length && batchEntries.length < FILE_STATUS_LIMITS.maxEntriesPerFrame) {
      const norm = normalizePublicEntry(entries[entryIdx]);
      if (!norm) return null;
      if (entryIds.has(norm.item_id)) {
        if (batchEntries.length === 0) return null;
        break;
      }
      const rowBytes = encoder.encode(JSON.stringify(norm)).byteLength;
      const comma = batchEntries.length === 0 ? 0 : 1;
      if (used + comma + rowBytes > limit) {
        if (batchEntries.length === 0) return null;
        break;
      }
      used += comma + rowBytes;
      batchEntries.push(norm);
      entryIds.add(norm.item_id);
      entryIdx += 1;
    }

    const removedIds = new Set();
    while (remIdx < removedItemIds.length && batchRemoved.length < FILE_STATUS_LIMITS.maxRemovedIdsPerFrame) {
      const id = removedItemIds[remIdx];
      if (!isValidIdentifier(id) || entryIds.has(id)) return null;
      if (removedIds.has(id)) {
        if (batchEntries.length === 0 && batchRemoved.length === 0) return null;
        break;
      }
      const idBytes = encoder.encode(JSON.stringify(id)).byteLength;
      const comma = batchRemoved.length === 0 ? 0 : 1;
      if (used + comma + idBytes > limit) {
        if (batchEntries.length === 0 && batchRemoved.length === 0) return null;
        break;
      }
      used += comma + idBytes;
      batchRemoved.push(id);
      removedIds.add(id);
      remIdx += 1;
    }

    const encoded = encodeDeltaFrame({
      space_id: spaceId,
      access_generation: gen,
      base_status_seq: baseSeq,
      status_seq: nextSeq,
      entries: batchEntries,
      removed_item_ids: batchRemoved,
    }, limit);
    if (!encoded) return null;
    frames.push(encoded);
    currentBig = nextBig;
  }
  return { frames, endSeq: currentBig.toString() };
}

// ---------------------------------------------------------------------------
// Bounded Async Verification Runner
// ---------------------------------------------------------------------------

export async function runBoundedVerifications(
  items,
  maxConcurrency = FILE_STATUS_LIMITS.maxConcurrentOwnerVerifications,
  operation,
  signal,
) {
  if (!Array.isArray(items) || items.length === 0) return [];
  const cap = Math.max(1, Math.min(FILE_STATUS_LIMITS.maxConcurrentOwnerVerifications, maxConcurrency, items.length));
  const results = [];
  let nextIdx = 0;

  async function worker() {
    while (!signal?.aborted) {
      const i = nextIdx;
      if (i >= items.length) return;
      nextIdx += 1;
      const result = await operation(items[i], i);
      if (signal?.aborted) return;
      results.push(result);
    }
  }

  const workers = [];
  for (let w = 0; w < cap; w += 1) {
    workers.push(worker());
  }
  await Promise.all(workers);
  return results;
}

// ---------------------------------------------------------------------------
// Subscriber State Machine (mirrors Swift SpaceFileStatus.ClientStore)
// ---------------------------------------------------------------------------

export function createFileStatusClientStore(expectedSpaceId) {
  let organizerOnline = false;
  let activeGeneration = null; // bigint | null
  let activeGenerationStr = null; // string | null
  let lastSnapshotId = 0n;
  let appliedStatusSeq = null; // bigint | null
  let hasCompleteSnapshot = false;
  let statusesByItemId = new Map();
  let catalogFileVersions = new Map();
  let draft = null;
  let pendingDeltas = [];

  function cloneStatusesObject() {
    const out = Object.create(null);
    for (const [id, st] of statusesByItemId.entries()) {
      out[id] = { ...st };
    }
    return out;
  }

  function clearDraftAndPending() {
    draft = null;
    pendingDeltas = [];
  }

  function applyDeltaLocked(frame) {
    const changed = [];
    for (let i = 0; i < frame.entries.length; i += 1) {
      const live = toLiveFileStatus(frame.entries[i]);
      if (!live) continue;
      statusesByItemId.set(live.itemId, live);
      changed.push({ ...live });
    }
    for (let i = 0; i < frame.removed_item_ids.length; i += 1) {
      statusesByItemId.delete(frame.removed_item_ids[i]);
    }
    appliedStatusSeq = BigInt(frame.status_seq);
    return {
      type: 'updated',
      changed,
      removedItemIds: frame.removed_item_ids.slice(),
      accessGeneration: frame.access_generation,
      statusSeq: frame.status_seq,
    };
  }

  function setCatalogVersions(versionsObj) {
    const next = new Map();
    if (isPlainObject(versionsObj)) {
      for (const [k, v] of Object.entries(versionsObj)) {
        if (typeof v === 'string') next.set(k, v);
      }
    }
    catalogFileVersions = next;
  }

  return {
    beginGeneration(generation, versionsObj = {}) {
      const genStr = parseCanonicalUInt64(generation);
      if (genStr === null) return null;
      const gen = BigInt(genStr);
      // Stale generation MUST NOT overwrite catalogFileVersions or reset state.
      if (activeGeneration !== null && gen < activeGeneration) return null;
      setCatalogVersions(versionsObj);
      if (activeGeneration !== null && gen === activeGeneration) return null;
      activeGeneration = gen;
      activeGenerationStr = genStr;
      organizerOnline = true;
      lastSnapshotId = 0n;
      appliedStatusSeq = null;
      hasCompleteSnapshot = false;
      clearDraftAndPending();
      const hadStatuses = statusesByItemId.size > 0;
      statusesByItemId = new Map();
      return hadStatuses ? { type: 'cleared', reason: 'owner_offline' } : null;
    },

    reset(reason = 'organizer_offline') {
      const hadState = statusesByItemId.size > 0 || hasCompleteSnapshot || draft !== null || organizerOnline;
      organizerOnline = false;
      activeGeneration = null;
      activeGenerationStr = null;
      lastSnapshotId = 0n;
      appliedStatusSeq = null;
      hasCompleteSnapshot = false;
      statusesByItemId = new Map();
      catalogFileVersions = new Map();
      clearDraftAndPending();
      return hadState ? { type: 'cleared', reason } : null;
    },

    discardForResync() {
      // Preserve generation and snapshot/status_seq floors while hiding unconfirmed state.
      hasCompleteSnapshot = false;
      statusesByItemId = new Map();
      clearDraftAndPending();
    },

    applySnapshotPage(rawFrame) {
      const frame = decodeSnapshotFrame(rawFrame);
      if (!frame || frame.space_id !== expectedSpaceId || activeGeneration === null ||
          frame.access_generation !== activeGenerationStr) {
        return { kind: 'ignored' };
      }
      const frameSnapId = BigInt(frame.snapshot_id);
      const frameSeq = BigInt(frame.status_seq);

      if (appliedStatusSeq !== null && frameSeq < appliedStatusSeq) {
        return { kind: 'ignored' };
      }
      if (frameSnapId < lastSnapshotId) {
        return { kind: 'ignored' };
      }
      if (frameSnapId === lastSnapshotId && hasCompleteSnapshot) {
        return { kind: 'ignored' };
      }

      if (draft !== null) {
        if (frameSnapId < draft.snapshotId) {
          return { kind: 'ignored' };
        }
        if (frameSnapId > draft.snapshotId) {
          if (frame.page_index !== 0) {
            clearDraftAndPending();
            return { kind: 'needs_resync' };
          }
          clearDraftAndPending();
        } else {
          if (frameSeq !== draft.statusSeq ||
              frame.total_pages !== draft.totalPages ||
              frame.page_index !== draft.nextPageIndex) {
            clearDraftAndPending();
            return { kind: 'needs_resync' };
          }
        }
      } else if (frame.page_index !== 0) {
        return { kind: 'needs_resync' };
      }

      if (draft === null) {
        draft = {
          snapshotId: frameSnapId,
          statusSeq: frameSeq,
          accessGeneration: frame.access_generation,
          totalPages: frame.total_pages,
          nextPageIndex: 0,
          entries: new Map(),
        };
      }

      if (draft.entries.size + frame.entries.length > FILE_STATUS_LIMITS.maxTotalSnapshotEntries) {
        clearDraftAndPending();
        return { kind: 'needs_resync' };
      }
      for (let i = 0; i < frame.entries.length; i += 1) {
        const entry = frame.entries[i];
        if (draft.entries.has(entry.item_id)) {
          clearDraftAndPending();
          return { kind: 'needs_resync' };
        }
        draft.entries.set(entry.item_id, entry);
      }
      draft.nextPageIndex += 1;

      if (draft.nextPageIndex < draft.totalPages) {
        return { kind: 'incomplete' };
      }

      const completed = draft;
      draft = null;
      organizerOnline = true;
      lastSnapshotId = completed.snapshotId;
      appliedStatusSeq = completed.statusSeq;
      hasCompleteSnapshot = true;

      const nextMap = new Map();
      for (const [itemId, entry] of completed.entries.entries()) {
        const live = toLiveFileStatus(entry);
        if (live) nextMap.set(itemId, live);
      }
      statusesByItemId = nextMap;

      if (pendingDeltas.length > 0) {
        const sorted = pendingDeltas.slice().sort((a, b) => {
          const sa = BigInt(a.status_seq);
          const sb = BigInt(b.status_seq);
          return sa < sb ? -1 : sa > sb ? 1 : 0;
        });
        pendingDeltas = [];
        for (let i = 0; i < sorted.length; i += 1) {
          const delta = sorted[i];
          const deltaSeq = BigInt(delta.status_seq);
          if (deltaSeq <= appliedStatusSeq) continue;
          if (BigInt(delta.base_status_seq) !== appliedStatusSeq) {
            return { kind: 'needs_resync' };
          }
          applyDeltaLocked(delta);
        }
      }

      return {
        kind: 'completed',
        event: {
          type: 'snapshot',
          statuses: cloneStatusesObject(),
          accessGeneration: completed.accessGeneration,
          statusSeq: appliedStatusSeq.toString(),
        },
      };
    },

    applyDelta(rawFrame) {
      const frame = decodeDeltaFrame(rawFrame);
      if (!frame || frame.space_id !== expectedSpaceId || activeGeneration === null ||
          frame.access_generation !== activeGenerationStr) {
        return { kind: 'ignored' };
      }
      const deltaSeq = BigInt(frame.status_seq);
      if (draft !== null) {
        if (deltaSeq <= draft.statusSeq) return { kind: 'ignored' };
        if (pendingDeltas.some((d) => d.status_seq === frame.status_seq)) return { kind: 'ignored' };
        if (pendingDeltas.length >= FILE_STATUS_LIMITS.maxGuestPendingDeltas) {
          clearDraftAndPending();
          return { kind: 'needs_resync' };
        }
        pendingDeltas.push(frame);
        return { kind: 'incomplete' };
      }
      if (!hasCompleteSnapshot || appliedStatusSeq === null) {
        if (pendingDeltas.length >= FILE_STATUS_LIMITS.maxGuestPendingDeltas) {
          pendingDeltas = [];
          return { kind: 'needs_resync' };
        }
        if (!pendingDeltas.some((d) => d.status_seq === frame.status_seq)) {
          pendingDeltas.push(frame);
        }
        return { kind: 'incomplete' };
      }
      if (deltaSeq <= appliedStatusSeq) return { kind: 'ignored' };
      if (BigInt(frame.base_status_seq) !== appliedStatusSeq) {
        return { kind: 'needs_resync' };
      }
      return { kind: 'completed', event: applyDeltaLocked(frame) };
    },

    status(itemId, expectedContentVersion = undefined) {
      if (!organizerOnline || !hasCompleteSnapshot) return null;
      const live = statusesByItemId.get(itemId);
      if (!live) return null;
      const requiredVersion = expectedContentVersion !== undefined
        ? expectedContentVersion
        : catalogFileVersions.get(itemId);
      if (requiredVersion !== undefined &&
          live.reason !== 'missing_file_metadata' &&
          live.contentVersion !== requiredVersion) {
        return {
          itemId,
          contentVersion: requiredVersion,
          effectiveAvailability: 'owner_offline',
          verificationState: 'pending',
          failedHealth: null,
          reason: 'verification_pending',
          isOriginalVerified: false,
          canStartTransfer: false,
        };
      }
      return { ...live };
    },

    allStatuses() {
      if (!organizerOnline || !hasCompleteSnapshot) return Object.create(null);
      return cloneStatusesObject();
    },

    state() {
      return {
        organizerOnline,
        activeGeneration: activeGenerationStr,
        lastSnapshotId: lastSnapshotId.toString(),
        appliedStatusSeq: appliedStatusSeq !== null ? appliedStatusSeq.toString() : null,
        hasCompleteSnapshot,
        pendingDeltaCount: pendingDeltas.length,
        hasDraft: draft !== null,
      };
    },
  };
}

// ---------------------------------------------------------------------------
// Guest Subscription Controller (observer + optional native owner hook)
// ---------------------------------------------------------------------------

export function createFileStatusGuest({
  spaceId,
  current,
  sendControl,
  getMaxMessageSize = () => FILE_STATUS_LIMITS.maxFrameBytes,
  onEvent,
  onSession,
  onSnapshot,
  onDelta,
  disabled = false,
}) {
  const store = createFileStatusClientStore(spaceId);
  let closed = false;
  let subscribed = false;
  let activeGeneration = null;
  let checkSessionId = null;
  let resyncRetries = 0;

  function emit(event) {
    if (!event || !onEvent) return;
    try { onEvent(event); } catch { /* isolate UI listeners */ }
  }

  function maxNegotiatedBytes(cap) {
    const raw = getMaxMessageSize();
    const negotiated = typeof raw === 'number' && Number.isFinite(raw) && raw > 0
      ? Math.floor(raw) : cap;
    return Math.min(cap, negotiated);
  }

  function resetState(reason = 'organizer_offline') {
    subscribed = false;
    activeGeneration = null;
    checkSessionId = null;
    resyncRetries = 0;
    const cleared = store.reset(reason);
    if (cleared) emit(cleared);
  }

  function sendSubscribe(generation) {
    if (closed || !current()) {
      subscribed = false;
      return false;
    }
    const maxCtrl = maxNegotiatedBytes(FILE_STATUS_LIMITS.maxControlFrameBytes);
    const frame = encodeSubscribeFrame(generation, maxCtrl);
    if (!frame) return false;
    try {
      const ok = sendControl(frame);
      if (ok === false) {
        subscribed = false;
        return false;
      }
      subscribed = true;
      return true;
    } catch {
      subscribed = false;
      return false;
    }
  }

  function triggerResync() {
    if (closed || activeGeneration === null || !current()) return;
    if (resyncRetries >= FILE_STATUS_LIMITS.maxSnapshotResyncRetries) {
      resetState('organizer_offline');
      return;
    }
    // Hide unconfirmed statuses immediately while preserving seq/snapshot floors.
    store.discardForResync();
    emit({ type: 'cleared', reason: 'owner_offline' });
    resyncRetries += 1;
    sendSubscribe(activeGeneration);
  }

  return {
    sync(catalog) {
      if (closed || disabled || !current()) {
        resetState('organizer_offline');
        return false;
      }
      if (!isPlainObject(catalog) ||
          catalog.catalog_version !== 2 ||
          catalog.file_status_version !== 1 ||
          catalog.space_id !== spaceId) {
        resetState('organizer_offline');
        return false;
      }
      const gen = parseCanonicalUInt64(catalog.access_generation);
      if (gen === null) {
        resetState('organizer_offline');
        return false;
      }
      // Catalog rows carry no content_version; never pin previous live status as authoritative.
      const cleared = store.beginGeneration(gen, {});
      if (cleared) emit(cleared);
      if (activeGeneration !== null && BigInt(gen) < BigInt(activeGeneration)) {
        return false;
      }
      if (activeGeneration !== gen) {
        activeGeneration = gen;
        checkSessionId = null;
        subscribed = false;
        resyncRetries = 0;
      }
      if (subscribed) return true;
      return sendSubscribe(gen);
    },

    receiveFrame(data) {
      const type = peekFileStatusMessageType(data);
      if (type === null) return false;
      if (closed || disabled || !subscribed || activeGeneration === null || !current()) {
        return true;
      }
      const maxFrame = maxNegotiatedBytes(FILE_STATUS_LIMITS.maxFrameBytes);
      if (type === FILE_STATUS_TYPES.SESSION) {
        const maxCtrl = maxNegotiatedBytes(FILE_STATUS_LIMITS.maxControlFrameBytes);
        const frame = decodeSessionFrame(data, maxCtrl);
        if (!frame || frame.space_id !== spaceId || frame.access_generation !== activeGeneration) {
          return true;
        }
        const changed = checkSessionId !== frame.check_session_id;
        checkSessionId = frame.check_session_id;
        if (onSession) {
          try { onSession(frame, changed); } catch {}
        }
        return true;
      }
      if (type === FILE_STATUS_TYPES.SNAPSHOT) {
        const frame = decodeSnapshotFrame(data, maxFrame);
        if (!frame) {
          triggerResync();
          return true;
        }
        const result = store.applySnapshotPage(frame);
        if (result.kind === 'completed') {
          resyncRetries = 0;
          emit(result.event);
          if (onSnapshot) {
            try { onSnapshot(result.event); } catch {}
          }
        } else if (result.kind === 'needs_resync') {
          triggerResync();
        }
        return true;
      }
      if (type === FILE_STATUS_TYPES.DELTA) {
        const frame = decodeDeltaFrame(data, maxFrame);
        if (!frame) {
          triggerResync();
          return true;
        }
        const result = store.applyDelta(frame);
        if (result.kind === 'completed') {
          emit(result.event);
          if (onDelta) {
            try { onDelta(result.event); } catch {}
          }
        } else if (result.kind === 'needs_resync') {
          triggerResync();
        }
        return true;
      }
      return true;
    },

    close(reason = 'organizer_offline') {
      if (closed) return;
      closed = true;
      resetState(reason);
    },

    fileStatus(itemId, expectedContentVersion = undefined) {
      if (closed) return null;
      return store.status(itemId, expectedContentVersion);
    },

    allFileStatuses() {
      if (closed) return Object.create(null);
      return store.allStatuses();
    },

    subscribed() {
      return !closed && subscribed;
    },

    currentCheckSessionId() {
      return closed ? null : checkSessionId;
    },

    activeGeneration() {
      return closed ? null : activeGeneration;
    },

    debugState() {
      return {
        closed,
        subscribed,
        activeGeneration,
        checkSessionId,
        resyncRetries,
        ...store.state(),
      };
    },
  };
}
