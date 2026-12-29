import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { randomBytes } from 'node:crypto';
import { EventEmitter, on } from 'node:events';
import {
  hostCatalogChannels,
  type FileStatusDeltaResult,
  type FileStatusPolicy,
  type FileStatusSubscribeResult,
  type FileStatusSyncResult,
} from '../src/p2p/spaceHostChannel.ts';
import {
  connectSpaceGuest,
  createTauriSpaceGuestOwnerVerifier,
  type GuestChannelEvent,
  type SpaceGuestOwnerVerifier,
} from '../src/p2p/spaceGuestChannel.ts';
import {
  startNativeSpaceHostWithDeps,
  type NativeSpaceHostDeps,
} from '../src/p2p/nativeSpaceHost.ts';
import type { SpaceHostEvent } from '../src/p2p/spaceHost.ts';
import {
  FILE_STATUS_LIMITS,
  FILE_STATUS_TYPES,
  decodeInvalidateFrame,
  decodeReportFrame,
  decodeSessionFrame,
  decodeSnapshotFrame,
  decodeDeltaFrame,
  encodeInvalidateFrame,
  encodeReportFrame,
  encodeSubscribeFrame,
  FORBIDDEN_PUBLIC_FIELDS,
  packInvalidateFrames,
  type FileStatusPublicEntry,
  type SpaceFileStatusEvent,
} from '../../../../Server/signaling/public/assets/space-file-status.js';

const tick = () => new Promise<void>(resolve => setImmediate(resolve));
const enc = new TextEncoder();
const dec = new TextDecoder();
const toBuf = (obj: unknown): ArrayBuffer => {
  const bytes = enc.encode(JSON.stringify(obj));
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
};
const parseBytes = (data: Uint8Array | ArrayBuffer) =>
  JSON.parse(dec.decode(data instanceof ArrayBuffer ? new Uint8Array(data) : data));

// In-memory policy mimicking Rust HostFileStatusSession for deterministic TS channel tests.
function createFakeHostFileStatusPolicy(options: {
  spaceId: string;
  organizerId: string;
  items: Array<{ itemId: string; ownerId: string; contentVersion: string; kind: 'file' | 'note'; sizeBytes?: number }>;
  organizerHealth?: (itemId: string) => 'available' | 'version_changed' | 'file_moved';
}) {
  let activeSessionId: string | null = null;
  let generation = 1;
  let stopped = false;
  let docLoads = 0;
  let docWrites = 0;
  let acceptedReports = 0;
  let rejectedReports = 0;
  let orgSeq = 0;
  let checkSeq = 0;
  const connected = new Map<string, { binding: string; key: string; checkSessionId: string; gen: number }>();
  const reports = new Map<string, { ownerId: string; connId: string; gen: number; seq: bigint; health: 'available' | 'volume_disconnected' | 'file_moved' | 'version_changed' | 'access_denied'; cv: string }>();
  const floors = new Map<string, bigint>();
  const entriesById = new Map<string, FileStatusPublicEntry>();
  const ownerMap = new Map<string, { ownerId: string; cv: string }>();
  for (const item of options.items) {
    if (item.kind === 'file') {
      ownerMap.set(item.itemId, { ownerId: item.ownerId, cv: item.contentVersion });
    }
  }
  const metrics = () => ({ documentLoads: docLoads, documentWrites: docWrites, acceptedReports, rejectedReports });

  const evaluateItem = (itemId: string): FileStatusPublicEntry | null => {
    const meta = ownerMap.get(itemId);
    if (!meta) return null;
    if (meta.ownerId === options.organizerId) {
      const r = reports.get(itemId);
      if (!r || r.gen !== generation) {
        return { item_id: itemId, content_version: meta.cv, effective_availability: 'owner_offline', verification_state: 'pending', reason: 'verification_pending' };
      }
      if (r.health !== 'available') {
        return { item_id: itemId, content_version: meta.cv, effective_availability: r.health, verification_state: 'failed', failed_health: r.health, reason: 'verification_failed' };
      }
      return { item_id: itemId, content_version: meta.cv, effective_availability: 'available', verification_state: 'verified', reason: 'available' };
    }
    const sess = connected.get(meta.ownerId);
    if (!sess || sess.gen !== generation) {
      return { item_id: itemId, content_version: meta.cv, effective_availability: 'owner_offline', verification_state: 'not_applicable', reason: 'owner_offline' };
    }
    const r = reports.get(itemId);
    if (!r || r.ownerId !== meta.ownerId || r.connId !== sess.checkSessionId || r.gen !== generation || r.cv !== meta.cv) {
      return { item_id: itemId, content_version: meta.cv, effective_availability: 'owner_offline', verification_state: 'pending', reason: 'verification_pending' };
    }
    if (r.health !== 'available') {
      return { item_id: itemId, content_version: meta.cv, effective_availability: r.health, verification_state: 'failed', failed_health: r.health, reason: 'verification_failed' };
    }
    return { item_id: itemId, content_version: meta.cv, effective_availability: 'available', verification_state: 'verified', reason: 'available' };
  };

  const diffItems = (ids: string[]): FileStatusPublicEntry[] => {
    const changed: FileStatusPublicEntry[] = [];
    for (const id of ids) {
      const next = evaluateItem(id);
      if (!next) continue;
      const prev = entriesById.get(id);
      if (!prev || JSON.stringify(prev) !== JSON.stringify(next)) {
        entriesById.set(id, next);
        changed.push(next);
      }
    }
    return changed;
  };

  const hostEvents: SpaceFileStatusEvent[] = [];
  let reverifyBatches = new Map<string, { sessionId: string; gen: number; items: string[] }>();
  let delayNextReverify: (() => Promise<void>) | undefined;
  const peerKeys = new Map<string, string>();
  const setPeerKey = (peerId: string, key: string) => peerKeys.set(peerId, key);

  const policy: FileStatusPolicy = {
    onFileStatus: ev => hostEvents.push(ev),
    async openSession({ hostSessionId }) {
      docLoads += 1;
      stopped = false;
      activeSessionId = hostSessionId;
      entriesById.clear();
      const snap: FileStatusPublicEntry[] = [];
      for (const id of ownerMap.keys()) {
        const e = evaluateItem(id)!;
        entriesById.set(id, e);
        snap.push(e);
      }
      return {
        accessGeneration: String(generation),
        generationChanged: true,
        changedEntries: [],
        removedItemIds: [],
        snapshotEntries: snap,
        newOrganizerItemIds: [...ownerMap.entries()].filter(([, m]) => m.ownerId === options.organizerId).map(([id]) => id),
        metrics: metrics(),
      };
    },
    async closeSession({ hostSessionId }) {
      if (activeSessionId === hostSessionId) {
        stopped = true;
        activeSessionId = null;
        connected.clear();
        reports.clear();
        entriesById.clear();
      }
    },
    async syncCatalog({ hostSessionId, forceGenerationReset }): Promise<FileStatusSyncResult> {
      if (stopped || activeSessionId !== hostSessionId) throw new Error('stale session');
      docLoads += 1;
      if (forceGenerationReset) {
        generation += 1;
        connected.clear();
        reports.clear();
      }
      const snap: FileStatusPublicEntry[] = [];
      for (const id of ownerMap.keys()) {
        const e = evaluateItem(id)!;
        entriesById.set(id, e);
        snap.push(e);
      }
      return {
        accessGeneration: String(generation),
        generationChanged: Boolean(forceGenerationReset),
        changedEntries: [],
        removedItemIds: [],
        snapshotEntries: snap,
        newOrganizerItemIds: [],
        metrics: metrics(),
      };
    },
    async subscribe({ hostSessionId, peerId, peerKey, connectionBinding, accessGeneration }): Promise<FileStatusSubscribeResult> {
      if (stopped || activeSessionId !== hostSessionId) throw new Error('stale session');
      if (accessGeneration !== String(generation)) throw new Error('stale generation');
      const expectedKey = peerKeys.get(peerId);
      if (expectedKey && expectedKey !== peerKey) throw new Error('key mismatch');
      const prev = connected.get(peerId);
      if (prev && prev.binding === connectionBinding && prev.key === peerKey && prev.gen === generation) {
        return {
          accessGeneration: String(generation),
          checkSessionId: prev.checkSessionId,
          isNewOwnerSession: false,
          ownerChangedEntries: [],
          snapshotEntries: [...entriesById.values()],
          metrics: metrics(),
        };
      }
      const nextSession = `fchk-${++checkSeq}`;
      connected.set(peerId, { binding: connectionBinding, key: peerKey, checkSessionId: nextSession, gen: generation });
      for (const [id, r] of reports) {
        if (r.ownerId === peerId) reports.delete(id);
      }
      const owned = [...ownerMap.entries()].filter(([, m]) => m.ownerId === peerId).map(([id]) => id);
      const changed = diffItems(owned);
      return {
        accessGeneration: String(generation),
        checkSessionId: nextSession,
        isNewOwnerSession: true,
        ownerChangedEntries: changed,
        snapshotEntries: [...entriesById.values()],
        metrics: metrics(),
      };
    },
    async disconnectPeer({ hostSessionId, peerId, connectionBinding }): Promise<FileStatusDeltaResult> {
      if (stopped || activeSessionId !== hostSessionId) {
        return { accessGeneration: String(generation), changedEntries: [], removedItemIds: [], metrics: metrics() };
      }
      const cur = connected.get(peerId);
      if (!cur || cur.binding !== connectionBinding) {
        return { accessGeneration: String(generation), changedEntries: [], removedItemIds: [], metrics: metrics() };
      }
      connected.delete(peerId);
      for (const [id, r] of reports) {
        if (r.ownerId === peerId) reports.delete(id);
      }
      const owned = [...ownerMap.entries()].filter(([, m]) => m.ownerId === peerId).map(([id]) => id);
      return {
        accessGeneration: String(generation),
        changedEntries: diffItems(owned),
        removedItemIds: [],
        metrics: metrics(),
      };
    },
    async report({ hostSessionId, peerId, peerKey, connectionBinding, checkSessionId, accessGeneration, reports: batch }): Promise<FileStatusDeltaResult> {
      if (stopped || activeSessionId !== hostSessionId) {
        rejectedReports += 1;
        return { accessGeneration: String(generation), changedEntries: [], removedItemIds: [], metrics: metrics() };
      }
      const cur = connected.get(peerId);
      if (!cur || cur.binding !== connectionBinding || cur.key !== peerKey ||
          cur.checkSessionId !== checkSessionId || accessGeneration !== String(generation)) {
        rejectedReports += 1;
        return { accessGeneration: String(generation), changedEntries: [], removedItemIds: [], metrics: metrics() };
      }
      const acceptedIds: string[] = [];
      for (const rep of batch) {
        const meta = ownerMap.get(rep.item_id);
        const seq = BigInt(rep.check_sequence);
        const floor = floors.get(`${peerId}:${rep.item_id}`) ?? 0n;
        if (!meta || meta.ownerId !== peerId || meta.cv !== rep.content_version || seq <= floor) {
          rejectedReports += 1;
          continue;
        }
        floors.set(`${peerId}:${rep.item_id}`, seq);
        reports.set(rep.item_id, { ownerId: peerId, connId: checkSessionId, gen: generation, seq, health: rep.health, cv: rep.content_version });
        acceptedReports += 1;
        acceptedIds.push(rep.item_id);
      }
      return {
        accessGeneration: String(generation),
        changedEntries: diffItems(acceptedIds),
        removedItemIds: [],
        metrics: metrics(),
      };
    },
    async invalidate({ hostSessionId, peerId, peerKey, connectionBinding, checkSessionId, accessGeneration, items }): Promise<FileStatusDeltaResult> {
      if (stopped || activeSessionId !== hostSessionId) {
        rejectedReports += 1;
        return { accessGeneration: String(generation), changedEntries: [], removedItemIds: [], metrics: metrics() };
      }
      const cur = connected.get(peerId);
      if (!cur || cur.binding !== connectionBinding || cur.key !== peerKey ||
          cur.checkSessionId !== checkSessionId || accessGeneration !== String(generation)) {
        rejectedReports += 1;
        return { accessGeneration: String(generation), changedEntries: [], removedItemIds: [], metrics: metrics() };
      }
      const invalidated: string[] = [];
      for (const inv of items) {
        const meta = ownerMap.get(inv.item_id);
        if (!meta || meta.ownerId !== peerId) {
          rejectedReports += 1;
          continue;
        }
        const minSeq = BigInt(inv.min_check_sequence);
        if (minSeq > 1n) {
          const prevFloor = floors.get(`${peerId}:${inv.item_id}`) ?? 0n;
          if (minSeq - 1n > prevFloor) floors.set(`${peerId}:${inv.item_id}`, minSeq - 1n);
        }
        if (reports.get(inv.item_id)?.ownerId === peerId) reports.delete(inv.item_id);
        invalidated.push(inv.item_id);
      }
      return {
        accessGeneration: String(generation),
        changedEntries: diffItems(invalidated),
        removedItemIds: [],
        metrics: metrics(),
      };
    },
    async invalidateOrganizer({ hostSessionId, itemId }): Promise<FileStatusDeltaResult> {
      if (stopped || activeSessionId !== hostSessionId) {
        return { accessGeneration: String(generation), changedEntries: [], removedItemIds: [], metrics: metrics() };
      }
      const meta = ownerMap.get(itemId);
      if (!meta || meta.ownerId !== options.organizerId) {
        return { accessGeneration: String(generation), changedEntries: [], removedItemIds: [], metrics: metrics() };
      }
      reports.delete(itemId);
      return {
        accessGeneration: String(generation),
        changedEntries: diffItems([itemId]),
        removedItemIds: [],
        metrics: metrics(),
      };
    },
    async beginOrganizerReverify({ hostSessionId, itemIds }) {
      if (stopped || activeSessionId !== hostSessionId) throw new Error('stale session');
      const ids = itemIds ?? [...ownerMap.entries()].filter(([, m]) => m.ownerId === options.organizerId).map(([id]) => id);
      const validIds = ids.filter(id => ownerMap.get(id)?.ownerId === options.organizerId);
      for (const id of validIds) reports.delete(id);
      const batchId = `batch-${++orgSeq}`;
      reverifyBatches.set(batchId, { sessionId: hostSessionId, gen: generation, items: validIds });
      return {
        batchId,
        accessGeneration: String(generation),
        invalidatedEntries: diffItems(validIds),
        jobCount: validIds.length,
      };
    },
    async runOrganizerReverify({ hostSessionId, batchId }): Promise<FileStatusDeltaResult> {
      const batch = reverifyBatches.get(batchId);
      reverifyBatches.delete(batchId);
      if (delayNextReverify) {
        const fn = delayNextReverify;
        delayNextReverify = undefined;
        await fn();
      }
      if (!batch || stopped || activeSessionId !== hostSessionId || batch.sessionId !== hostSessionId || batch.gen !== generation) {
        return { accessGeneration: String(generation), changedEntries: [], removedItemIds: [], metrics: metrics() };
      }
      const accepted: string[] = [];
      for (const id of batch.items) {
        const meta = ownerMap.get(id)!;
        const health = options.organizerHealth ? options.organizerHealth(id) : 'available';
        reports.set(id, { ownerId: options.organizerId, connId: 'org', gen: generation, seq: BigInt(++orgSeq), health, cv: meta.cv });
        acceptedReports += 1;
        accepted.push(id);
      }
      return {
        accessGeneration: String(generation),
        changedEntries: diffItems(accepted),
        removedItemIds: [],
        metrics: metrics(),
      };
    },
  };

  return {
    policy,
    hostEvents,
    setPeerKey,
    metrics,
    setDelayNextReverify: (fn: () => Promise<void>) => { delayNextReverify = fn; },
    bumpGeneration: () => { generation += 1; connected.clear(); reports.clear(); },
  };
}

function assertNoPrivateLeak(bytes: Uint8Array | ArrayBuffer, label: string) {
  const msg = parseBytes(bytes);
  if (msg.type !== FILE_STATUS_TYPES.SNAPSHOT && msg.type !== FILE_STATUS_TYPES.DELTA) return;
  for (const k of FORBIDDEN_PUBLIC_FIELDS) {
    assert.equal(k in msg, false, `${label}: leaked top-level ${k}`);
  }
  for (const entry of msg.entries || []) {
    for (const k of FORBIDDEN_PUBLIC_FIELDS) {
      assert.equal(k in entry, false, `${label}: leaked entry ${k}`);
    }
  }
}

test('Windows host+two guests: both owner roles, spoof rejection, relink floor, reconnect, slow subscriber, isolated error', async t => {
  const spaceId = 'space-s42b-test';
  const orgId = 'dev-org';
  const ownerId = 'dev-owner';
  const obsId = 'dev-obs';
  const items = [
    { itemId: 'org-f1', ownerId: orgId, contentVersion: 'v1-org', kind: 'file' as const, sizeBytes: 120 },
    { itemId: 'owner-f1', ownerId: ownerId, contentVersion: 'v1-own', kind: 'file' as const, sizeBytes: 240 },
    { itemId: 'note-1', ownerId: orgId, contentVersion: '', kind: 'note' as const },
  ];
  const fake = createFakeHostFileStatusPolicy({ spaceId, organizerId: orgId, items });
  fake.setPeerKey(ownerId, 'key-owner');
  fake.setPeerKey(obsId, 'key-obs');

  const peers = new Map<string, { sent: Array<Uint8Array>; dc: any; pc: any }>();
  const makePeer = () => {
    const sent: Array<Uint8Array> = [];
    const dc: any = {
      readyState: 'open',
      bufferedAmount: 0,
      bufferedAmountLowThreshold: 0,
      onbufferedamountlow: null as (() => void) | null,
      send(data: Uint8Array) { sent.push(data instanceof Uint8Array ? data : new Uint8Array(data)); },
      close() { this.readyState = 'closed'; },
    };
    const pc: any = {
      sctp: { maxMessageSize: 32768 },
      createDataChannel() { return dc; },
      async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
      async setLocalDescription(d: any) { this.localDescription = d; },
      async setRemoteDescription(d: any) { this.remoteDescription = d; },
      async addIceCandidate() {},
      close() { this.closed = true; },
    };
    return { sent, dc, pc };
  };
  let nextPeerId = '';
  const channels = hostCatalogChannels(
    spaceId,
    { offer: () => {}, sendIce: () => {} },
    async req => {
      const v2 = req.catalogVersion === 2;
      return JSON.stringify({
        type: 'SPACE_CATALOG_SNAPSHOT',
        revision: '1',
        offset: 0,
        space: { title: 'Room', preferred_view: 'board' },
        ...(v2 ? { catalog_version: 2, file_status_version: 1, space_id: spaceId, access_generation: '1', zones: [] } : {}),
        items: [
          {
            item_id: 'org-f1', author_device_id: orgId, title: 'Org.bin', kind: 'file', file_size_bytes: 120,
            ...(v2 ? { item_revision: '1', access_generation: '1' } : { availability: 'offline' }),
          },
          {
            item_id: 'owner-f1', author_device_id: ownerId, title: 'Owner.bin', kind: 'file', file_size_bytes: 240,
            ...(v2 ? { item_revision: '1', access_generation: '1' } : { availability: 'offline' }),
          },
          {
            item_id: 'note-1', author_device_id: orgId, title: 'Note', kind: 'note',
            note_text: '{"type":"SPACE_FILE_STATUS_SNAPSHOT","fake":true}',
            ...(v2 ? { item_revision: '1', access_generation: '1' } : {}),
          },
        ],
      });
    },
    () => {
      const p = makePeer();
      peers.set(nextPeerId, p);
      return p.pc;
    },
    undefined, undefined, undefined, undefined, undefined, undefined,
    fake.policy,
  );
  t.after(channels.close);

  channels.handle({ type: 'ready', inviteUrl: 'https://dd.denbych.com/space/x?i=y#z', pin: '1234', iceServers: [] });
  await tick();
  await channels.reverifyOrganizerFiles();
  assert.equal(channels.fileStatus('org-f1')?.isOriginalVerified, true);
  assert.equal(channels.fileStatus('org-f1')?.canStartTransfer, false);

  const connectPeer = async (peerId: string, key: string) => {
    nextPeerId = peerId;
    channels.handle({ type: 'admitted', peerId, role: 'member', publicKeyB64: key });
    channels.handle({ type: 'answer', peerId, sdp: 'v=0' });
    await tick();
    const p = peers.get(peerId)!;
    p.dc.onopen();
    await p.dc.onmessage({ data: toBuf({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
    await tick();
    const sub = encodeSubscribeFrame('1')!;
    await p.dc.onmessage({ data: sub.buffer.slice(sub.byteOffset, sub.byteOffset + sub.byteLength) });
    await tick();
    await new Promise(r => setTimeout(r, 15));
    return p;
  };

  const ownerP = await connectPeer(ownerId, 'key-owner');
  const obsP = await connectPeer(obsId, 'key-obs');

  // Parse SESSION frames and verify check_session_id exists and is distinct.
  const ownerSess = ownerP.sent.map(d => decodeSessionFrame(d)).find(Boolean)!;
  const obsSess = obsP.sent.map(d => decodeSessionFrame(d)).find(Boolean)!;
  assert.ok(ownerSess && obsSess);
  assert.notEqual(ownerSess.check_session_id, obsSess.check_session_id);

  // Observer spoof report for owner-f1 must be rejected.
  const spoof = encodeReportFrame({
    space_id: spaceId, access_generation: '1', check_session_id: obsSess.check_session_id,
    reports: [{ item_id: 'owner-f1', content_version: 'v1-own', check_sequence: '1', health: 'available', checked_at_ms: 1735400000000 }],
  })!;
  await obsP.dc.onmessage({ data: spoof.buffer.slice(spoof.byteOffset, spoof.byteOffset + spoof.byteLength) });
  await tick();
  assert.equal(channels.fileStatus('owner-f1')?.verificationState, 'pending');

  // Owner valid report verifies owner-f1.
  const rep1 = encodeReportFrame({
    space_id: spaceId, access_generation: '1', check_session_id: ownerSess.check_session_id,
    reports: [{ item_id: 'owner-f1', content_version: 'v1-own', check_sequence: '1', health: 'available', checked_at_ms: 1735400000000, binding_fingerprint: 'a'.repeat(64) }],
  })!;
  await ownerP.dc.onmessage({ data: rep1.buffer.slice(rep1.byteOffset, rep1.byteOffset + rep1.byteLength) });
  await tick();
  assert.equal(channels.fileStatus('owner-f1')?.isOriginalVerified, true);
  assert.equal(channels.fileStatus('owner-f1')?.canStartTransfer, false);

  // Relink invalidate with min_check_sequence=4 rejects late seq=2,3 and accepts seq=4.
  const inv = encodeInvalidateFrame({
    space_id: spaceId, access_generation: '1', check_session_id: ownerSess.check_session_id,
    items: [{ item_id: 'owner-f1', min_check_sequence: '4' }],
  })!;
  await ownerP.dc.onmessage({ data: inv.buffer.slice(inv.byteOffset, inv.byteOffset + inv.byteLength) });
  await tick();
  assert.equal(channels.fileStatus('owner-f1')?.verificationState, 'pending');

  const staleRep = encodeReportFrame({
    space_id: spaceId, access_generation: '1', check_session_id: ownerSess.check_session_id,
    reports: [{ item_id: 'owner-f1', content_version: 'v1-own', check_sequence: '3', health: 'available', checked_at_ms: 1735400000000 }],
  })!;
  await ownerP.dc.onmessage({ data: staleRep.buffer.slice(staleRep.byteOffset, staleRep.byteOffset + staleRep.byteLength) });
  await tick();
  assert.equal(channels.fileStatus('owner-f1')?.verificationState, 'pending');

  const freshRep = encodeReportFrame({
    space_id: spaceId, access_generation: '1', check_session_id: ownerSess.check_session_id,
    reports: [{ item_id: 'owner-f1', content_version: 'v1-own', check_sequence: '4', health: 'available', checked_at_ms: 1735400000000 }],
  })!;
  await ownerP.dc.onmessage({ data: freshRep.buffer.slice(freshRep.byteOffset, freshRep.byteOffset + freshRep.byteLength) });
  await tick();
  assert.equal(channels.fileStatus('owner-f1')?.isOriginalVerified, true);

  // Slow subscriber queue overflow (> 64 frames) triggers overflow + recovery snapshot on drain.
  obsP.dc.bufferedAmount = FILE_STATUS_LIMITS.transportHighWaterBytes + 1;
  const beforeObsLen = obsP.sent.length;
  for (let i = 0; i < 70; i += 1) {
    const seq = String(5 + i);
    const invLoop = encodeInvalidateFrame({
      space_id: spaceId, access_generation: '1', check_session_id: ownerSess.check_session_id,
      items: [{ item_id: 'owner-f1', min_check_sequence: seq }],
    })!;
    await ownerP.dc.onmessage({ data: invLoop.buffer.slice(invLoop.byteOffset, invLoop.byteOffset + invLoop.byteLength) });
    const repLoop = encodeReportFrame({
      space_id: spaceId, access_generation: '1', check_session_id: ownerSess.check_session_id,
      reports: [{ item_id: 'owner-f1', content_version: 'v1-own', check_sequence: seq, health: i % 2 === 0 ? 'file_moved' : 'available', checked_at_ms: 1735400000000 }],
    })!;
    await ownerP.dc.onmessage({ data: repLoop.buffer.slice(repLoop.byteOffset, repLoop.byteOffset + repLoop.byteLength) });
  }
  await new Promise(r => setTimeout(r, 30));
  assert.ok(channels.fileStatusMetrics().subscriberQueueOverflows > 0, 'slow subscriber must overflow bounded queue');
  assert.ok(channels.fileStatusMetrics().maxSubscriberQueueFrames <= FILE_STATUS_LIMITS.maxSubscriberQueueFrames);
  assert.ok(channels.fileStatusMetrics().maxSubscriberQueueBytes <= FILE_STATUS_LIMITS.maxSubscriberQueueBytes);
  obsP.dc.bufferedAmount = 0;
  obsP.dc.onbufferedamountlow?.();
  await tick();
  const recoverySnaps = obsP.sent.slice(beforeObsLen).map(d => decodeSnapshotFrame(d)).filter(Boolean);
  assert.ok(recoverySnaps.length >= 1, 'slow subscriber must recover with fresh snapshot after drain');

  // Channel send error on obsP is isolated and does NOT break ownerP.
  obsP.dc.send = () => { throw new Error('boom'); };
  await channels.invalidateOrganizerBinding('org-f1');
  await tick();
  assert.equal(obsP.dc.readyState, 'closed');
  assert.equal(ownerP.dc.readyState, 'open');

  // Zero private fields leaked on any observer wire frame.
  for (const frame of obsP.sent) assertNoPrivateLeak(frame, 'observer frame');

  // Reconnect / re-entry of owner in the SAME generation:
  // new check_session_id, old session report rejected, resets to pending until fresh report.
  ownerP.dc.close();
  channels.handle({ type: 'left', peerId: ownerId });
  await tick();
  assert.equal(channels.fileStatus('owner-f1')?.reason, 'owner_offline');
  const ownerP2 = await connectPeer(ownerId, 'key-owner');
  const ownerSess2 = ownerP2.sent.map(d => decodeSessionFrame(d)).find(Boolean)!;
  assert.ok(ownerSess2);
  assert.notEqual(ownerSess2.check_session_id, ownerSess.check_session_id, 'reconnect must assign fresh check_session_id');
  assert.equal(channels.fileStatus('owner-f1')?.verificationState, 'pending', 'reconnected owner files start pending');

  // Replay report using old check_session_id (with seq=100 above prior floor) -> must be rejected.
  const oldSessRep = encodeReportFrame({
    space_id: spaceId, access_generation: '1', check_session_id: ownerSess.check_session_id,
    reports: [{ item_id: 'owner-f1', content_version: 'v1-own', check_sequence: '100', health: 'available', checked_at_ms: 1735400000000 }],
  })!;
  await ownerP2.dc.onmessage({ data: oldSessRep.buffer.slice(oldSessRep.byteOffset, oldSessRep.byteOffset + oldSessRep.byteLength) });
  await tick();
  assert.equal(channels.fileStatus('owner-f1')?.verificationState, 'pending', 'old check_session_id report must be rejected');

  // Fresh report with new check_session_id (seq=100) verifies owner-f1 again.
  const newSessRep = encodeReportFrame({
    space_id: spaceId, access_generation: '1', check_session_id: ownerSess2.check_session_id,
    reports: [{ item_id: 'owner-f1', content_version: 'v1-own', check_sequence: '100', health: 'available', checked_at_ms: 1735400000000 }],
  })!;
  await ownerP2.dc.onmessage({ data: newSessRep.buffer.slice(newSessRep.byteOffset, newSessRep.byteOffset + newSessRep.byteLength) });
  await tick();
  assert.equal(channels.fileStatus('owner-f1')?.isOriginalVerified, true);

  // Saturate the inbound queue before the first asynchronous IPC completes.
  const overflowInv = encodeInvalidateFrame({
    space_id: spaceId, access_generation: '1', check_session_id: ownerSess2.check_session_id,
    items: [{ item_id: 'owner-f1', min_check_sequence: '101' }],
  })!;
  const pending = Array.from({ length: 128 }, () =>
    ownerP2.dc.onmessage({ data: newSessRep.buffer.slice(newSessRep.byteOffset, newSessRep.byteOffset + newSessRep.byteLength) }));
  await ownerP2.dc.onmessage({ data: overflowInv.buffer.slice(overflowInv.byteOffset, overflowInv.byteOffset + overflowInv.byteLength) });
  await Promise.all(pending);
  await tick();
  assert.equal(ownerP2.dc.readyState, 'closed');
  assert.equal(channels.fileStatus('owner-f1')?.reason, 'owner_offline');

  // Host without fileStatusPolicy strips file_status_version from v2 catalog snapshot.
  const noPolicyHost = hostCatalogChannels(
    spaceId,
    { offer: () => {}, sendIce: () => {} },
    async () => JSON.stringify({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, file_status_version: 1,
      space_id: spaceId, access_generation: '1', revision: '1', offset: 0,
      space: { title: 'Room', preferred_view: 'board' }, zones: [], items: [],
    }),
    () => {
      const p = makePeer();
      peers.set('no-pol', p);
      return p.pc;
    },
  );
  t.after(noPolicyHost.close);
  noPolicyHost.handle({ type: 'ready', inviteUrl: 'https://dd.denbych.com/space/x?i=y#z', pin: '1234', iceServers: [] });
  noPolicyHost.handle({ type: 'admitted', peerId: 'p1', role: 'viewer', publicKeyB64: 'k1' });
  noPolicyHost.handle({ type: 'answer', peerId: 'p1', sdp: 'v=0' });
  await tick();
  peers.get('no-pol')!.dc.onopen();
  await peers.get('no-pol')!.dc.onmessage({ data: toBuf({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
  await tick();
  const strippedSnap = parseBytes(peers.get('no-pol')!.sent[0]);
  assert.equal(strippedSnap.file_status_version, undefined, 'must not advertise capability without handler');
});

test('Windows guest channel: owner verification, version change mid-check, unsendable invalidate closes channel', async t => {
  const spaceId = 'space-guest-s42b';
  const bus = new EventEmitter();
  const outgoing = on(bus, 'outgoing');
  const next = async () => (await outgoing.next()).value[0];
  const socket: any = { send: (raw: string) => bus.emit('outgoing', JSON.parse(raw)), close() {} };
  const incoming = (msg: unknown) => socket.onmessage({ data: JSON.stringify(msg) });
  let dc: any;
  const sentToHost: Uint8Array[] = [];
  const events: GuestChannelEvent[] = [];
  const peer: any = {
    sctp: { maxMessageSize: 4096 },
    async setRemoteDescription() { this.remote = true; },
    async addIceCandidate() {},
    async createAnswer() { return { type: 'answer', sdp: 'v=0' }; },
    async setLocalDescription(d: any) { this.localDescription = d; },
    close() { this.closed = true; },
  };
  let admittedId = '';
  let verifyResolve: ((r: any) => void) | undefined;
  let verifyCalls = 0;
  let fpCalls = 0;
  const verifier: SpaceGuestOwnerVerifier = {
    get deviceId() { return admittedId; },
    async getBindingFingerprints(_sp, ids) {
      fpCalls += 1;
      const out: Record<string, string> = {};
      for (const id of ids) out[id] = 'b'.repeat(64);
      return out;
    },
    async verifyOwnedFiles({ items, signal }) {
      verifyCalls += 1;
      assert.ok(items.length === 1);
      if (verifyCalls === 1) {
        return await new Promise((resolve) => {
          verifyResolve = resolve;
          signal.addEventListener('abort', () => resolve([]));
        });
      }
      return [{
        item_id: items[0].item_id,
        content_version: items[0].content_version,
        check_sequence: items[0].check_sequence,
        health: 'available',
        checked_at_ms: 1735400000000,
        binding_fingerprint: 'b'.repeat(64),
      }];
    },
  };

  const guest = connectSpaceGuest(
    `https://dd.denbych.com/space/${spaceId}?i=demo#${randomBytes(32).toString('base64url')}`,
    'OwnerGuest', '0042',
    e => events.push(e),
    () => peer,
    () => socket,
    { ownerVerifier: verifier },
  );
  t.after(guest.close);

  incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
  const joinMsg = await next();
  admittedId = joinMsg.deviceId;
  incoming({ type: 'SPACE_JOIN_PENDING', peerId: admittedId, iceServers: [] });
  incoming({ type: 'SPACE_ADMITTED', peerId: admittedId, role: 'member', organizerDeviceId: 'org', organizerPublicKeyB64: 'org-key' });
  incoming({ type: 'SPACE_OFFER', fromPeerId: 'org', sdp: 'v=0' });
  await next();

  dc = {
    label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null, readyState: 'open',
    close() { this.closed = true; this.readyState = 'closed'; },
    send(data: Uint8Array) { sentToHost.push(data instanceof Uint8Array ? data : new Uint8Array(data)); },
  };
  peer.ondatachannel({ channel: dc });

  // Send v2 catalog with 1 owned file + note containing SPACE_FILE_STATUS_SNAPSHOT text.
  dc.onmessage({ data: toBuf({
    type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, file_status_version: 1,
    transfer_control_version: 1, direct_link_version: 1,
    space_id: spaceId, access_generation: '1', revision: '1', offset: 0,
    space: { title: 'Test', preferred_view: 'board' }, zones: [],
    items: [
      { item_id: 'remote', author_device_id: 'org', title: 'Remote', kind: 'file', file_size_bytes: 10, item_revision: '1', access_generation: '1' },
      { item_id: 'own-1', author_device_id: admittedId, title: 'File.bin', kind: 'file', file_size_bytes: 100, item_revision: '1', access_generation: '1' },
      { item_id: 'note-x', author_device_id: 'org', title: 'Tricky', kind: 'note', note_text: '{"type":"SPACE_FILE_STATUS_SNAPSHOT"}', item_revision: '1', access_generation: '1' },
    ],
  }) });
  await tick();
  assert.equal(guest.fileStatusSubscribed(), true);

  // Send SESSION and SNAPSHOT with pending v1 -> starts hanging verification #1.
  dc.onmessage({ data: toBuf({ type: FILE_STATUS_TYPES.SESSION, file_status_version: 1, space_id: spaceId, access_generation: '1', check_session_id: 'fchk-10' }) });
  dc.onmessage({ data: toBuf({
    type: FILE_STATUS_TYPES.SNAPSHOT, file_status_version: 1, space_id: spaceId, access_generation: '1',
    snapshot_id: '1', status_seq: '1', page_index: 0, total_pages: 1,
    entries: [{ item_id: 'remote', content_version: 'r1', effective_availability: 'available', verification_state: 'verified', reason: 'available' },
      { item_id: 'own-1', content_version: 'v1', effective_availability: 'owner_offline', verification_state: 'pending', reason: 'verification_pending' }],
  }) });
  await new Promise(r => setTimeout(r, 15));
  assert.equal(verifyCalls, 1);

  const transferId = guest.requestTransfer('remote');
  assert.ok(transferId);
  assert.equal(guest.requestTransfer('remote'), transferId);
  assert.equal(guest.requestTransfer('own-1'), null);
  assert.equal(guest.cancelTransfer(transferId), true);
  assert.equal(guest.cancelTransfer(transferId), false);
  assert.deepEqual(sentToHost.map(data => JSON.parse(new TextDecoder().decode(data)).type)
    .filter(type => type.startsWith('SPACE_TRANSFER_')), [
    'SPACE_TRANSFER_SUBSCRIBE', 'SPACE_TRANSFER_DIRECT_SUBSCRIBE', 'SPACE_TRANSFER_REQUEST', 'SPACE_TRANSFER_CANCEL',
  ]);

  // Content version changes mid-check from v1 to v2 -> stale v1 result MUST be dropped and v2 checked!
  dc.onmessage({ data: toBuf({
    type: FILE_STATUS_TYPES.DELTA, file_status_version: 1, space_id: spaceId, access_generation: '1',
    base_status_seq: '1', status_seq: '2',
    entries: [{ item_id: 'own-1', content_version: 'v2', effective_availability: 'owner_offline', verification_state: 'pending', reason: 'verification_pending' }],
    removed_item_ids: [],
  }) });
  verifyResolve!([{
    item_id: 'own-1', content_version: 'v1', check_sequence: '1', health: 'available',
    checked_at_ms: 1735400000000, binding_fingerprint: 'b'.repeat(64),
  }]);
  await new Promise(r => setTimeout(r, 25));
  assert.ok(verifyCalls >= 2, 'must re-verify updated pending version v2');
  const sentReports = sentToHost.map(d => decodeReportFrame(d, 512)).filter(Boolean);
  assert.equal(sentReports.length, 1);
  assert.equal(sentReports[0].reports[0].content_version, 'v2', 'stale v1 report must not be sent');
  assert.ok(fpCalls >= 2);

  // Pack 257 long IDs at 512 B and 8192 B budgets with zero drops.
  const longIds = Array.from({ length: 257 }, (_, i) => ({
    item_id: `item-${i}-${'z'.repeat(48)}`,
    min_check_sequence: '9007199254740999',
  }));
  for (const budget of [512, 8192]) {
    const frames = packInvalidateFrames({ spaceId, accessGeneration: '1', checkSessionId: 'fchk-10', items: longIds, maxFrameBytes: budget });
    assert.ok(frames && frames.every(f => f.byteLength <= budget));
    const got = frames.flatMap(f => decodeInvalidateFrame(f, budget)?.items ?? []);
    assert.deepEqual(got, longIds);
  }

  // If sending INVALIDATE fails, guest MUST close channel immediately so host resets stale status.
  dc.send = () => { throw new Error('send failed'); };
  assert.equal(guest.reverifyOwnedFiles(['own-1']), false);
  assert.equal(dc.closed, true);
  assert.equal(guest.fileStatus('own-1'), null);
  assert.equal(events.at(-1)?.type, 'ended');
});

test('BENCH-WIN-TS 10000 cards: frames, bytes, queue peak, 0 extra sync/pages, concurrent cursor & drag', async t => {
  const spaceId = 'space-bench-10k';
  const orgId = 'dev-org';
  const ownerA = 'dev-a';
  const ownerB = 'dev-b';
  const obsId = 'dev-obs';
  const items: Array<{ itemId: string; ownerId: string; contentVersion: string; kind: 'file' | 'note'; sizeBytes?: number }> = [];
  for (let i = 0; i < 5000; i += 1) {
    items.push({ itemId: `a-${i}`, ownerId: ownerA, contentVersion: 'v1', kind: 'file', sizeBytes: 1024 });
  }
  for (let i = 0; i < 3000; i += 1) {
    items.push({ itemId: `b-${i}`, ownerId: ownerB, contentVersion: 'v1', kind: 'file', sizeBytes: 1024 });
  }
  for (let i = 0; i < 2000; i += 1) {
    items.push({ itemId: `n-${i}`, ownerId: orgId, contentVersion: '', kind: 'note' });
  }
  const fake = createFakeHostFileStatusPolicy({ spaceId, organizerId: orgId, items });
  fake.setPeerKey(ownerA, 'key-a');
  fake.setPeerKey(ownerB, 'key-b');
  fake.setPeerKey(obsId, 'key-obs');

  const peers = new Map<string, { sent: Uint8Array[]; dc: any; pc: any }>();
  let nextPeer = '';
  const channels = hostCatalogChannels(
    spaceId,
    { offer: () => {}, sendIce: () => {} },
    async req => {
      const v2 = req.catalogVersion === 2;
      return JSON.stringify({
        type: 'SPACE_CATALOG_SNAPSHOT', revision: '1', offset: 0,
        space: { title: 'Bench', preferred_view: 'board' },
        ...(v2 ? { catalog_version: 2, file_status_version: 1, cursor_version: 1, drag_version: 1, space_id: spaceId, access_generation: '1', zones: [] } : {}),
        items: [{ item_id: 'n-0', author_device_id: orgId, title: 'N0', kind: 'note', ...(v2 ? { item_revision: '1', access_generation: '1' } : {}) }],
      });
    },
    () => {
      const sent: Uint8Array[] = [];
      const dc: any = {
        readyState: 'open', bufferedAmount: 0, bufferedAmountLowThreshold: 0, onbufferedamountlow: null,
        send(d: Uint8Array) { sent.push(d instanceof Uint8Array ? d : new Uint8Array(d)); },
        close() { this.readyState = 'closed'; },
      };
      const pc: any = {
        sctp: { maxMessageSize: 32768 },
        createDataChannel() { return dc; },
        async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
        async setLocalDescription(d: any) { this.localDescription = d; },
        async setRemoteDescription(d: any) { this.remoteDescription = d; },
        async addIceCandidate() {},
        close() {},
      };
      peers.set(nextPeer, { sent, dc, pc });
      return pc;
    },
    async () => JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: 'm', status: 'applied', revision: '2' }),
    undefined, undefined, undefined,
    { participants: async () => ({ generation: '1', expiresAtMs: null, name: 'Obs', role: 'member', ownerId: orgId, ownerName: 'Org' }) },
    {
      target: async () => ({ allowed: true, generation: '1', expiresAtMs: null, version: '1', targetKind: 'card', targetId: 'n-0', zoneId: null }),
      organizerTarget: async req => ({
        allowed: true,
        organizerDeviceId: orgId,
        generation: '1',
        expiresAtMs: null,
        targetKind: req.targetKind,
        targetId: req.targetId,
        zoneId: null,
        version: req.revision,
      }),
      organizerCommit: async () => JSON.stringify({ status: 'applied', revision: '2' }),
    },
    fake.policy,
  );
  t.after(channels.close);
  channels.handle({ type: 'ready', inviteUrl: 'https://dd.denbych.com/space/x?i=y#z', pin: '1234', iceServers: [] });
  await tick();

  const connect = async (id: string, key: string) => {
    nextPeer = id;
    channels.handle({ type: 'admitted', peerId: id, role: 'member', publicKeyB64: key });
    channels.handle({ type: 'answer', peerId: id, sdp: 'v=0' });
    await tick();
    const p = peers.get(id)!;
    p.dc.onopen();
    await p.dc.onmessage({ data: toBuf({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
    const sub = encodeSubscribeFrame('1')!;
    await p.dc.onmessage({ data: sub.buffer.slice(sub.byteOffset, sub.byteOffset + sub.byteLength) });
    await new Promise(r => setTimeout(r, 20));
    return p;
  };
  const pA = await connect(ownerA, 'key-a');
  const pObs = await connect(obsId, 'key-obs');
  const sessA = pA.sent.map(d => decodeSessionFrame(d)).find(Boolean)!;
  const obsPreLen = pObs.sent.length;
  const obsPreCatalog = pObs.sent.filter(d => parseBytes(d).type === 'SPACE_CATALOG_SNAPSHOT').length;

  // Send 5,000 reports in chunks of 100 while also publishing organizer cursor AND dragging a card.
  let dragToken: string | null = null;
  let dragPreviewOk = false;
  let dragCancelOk = false;
  const t0 = performance.now();
  for (let i = 0; i < 5000; i += 100) {
    const batch = Array.from({ length: 100 }, (_, j) => ({
      item_id: `a-${i + j}`,
      content_version: 'v1',
      check_sequence: '1',
      health: 'available' as const,
      checked_at_ms: 1735400000000,
    }));
    const rf = encodeReportFrame({
      space_id: spaceId, access_generation: '1', check_session_id: sessA.check_session_id, reports: batch,
    })!;
    assert.ok(rf.byteLength <= FILE_STATUS_LIMITS.maxFrameBytes);
    void pA.dc.onmessage({ data: rf.buffer.slice(rf.byteOffset, rf.byteOffset + rf.byteLength) });
    if (i === 2500) {
      channels.publishCursor(100, 200);
      dragToken = await channels.beginOrganizerDrag({ targetKind: 'card', targetId: 'n-0', revision: '1' });
      if (dragToken) {
        dragPreviewOk = channels.previewOrganizerDrag(dragToken, 120, 240);
        dragCancelOk = channels.cancelOrganizerDrag(dragToken);
      }
    }
  }
  await new Promise(r => setTimeout(r, 150));
  const deliverMs = performance.now() - t0;

  assert.ok(dragToken !== null, 'organizer drag must acquire grant during 5,000-report burst');
  assert.equal(dragPreviewOk, true, 'organizer drag preview must succeed during burst');
  assert.equal(dragCancelOk, true, 'organizer drag cancel must succeed during burst');

  const obsPost = pObs.sent.slice(obsPreLen);
  const deltaFrames = obsPost.map(d => decodeDeltaFrame(d)).filter(Boolean);
  const maxFrameBytes = obsPost.reduce((m, d) => Math.max(m, d.byteLength), 0);
  const totalBytes = obsPost.reduce((s, d) => s + d.byteLength, 0);
  const obsPostCatalog = pObs.sent.filter(d => parseBytes(d).type === 'SPACE_CATALOG_SNAPSHOT').length;
  const m = channels.fileStatusMetrics();

  assert.equal(channels.fileStatus('a-0')?.isOriginalVerified, true);
  assert.equal(channels.fileStatus('a-4999')?.isOriginalVerified, true);
  assert.equal(channels.fileStatus('b-0')?.verificationState, 'not_applicable');
  assert.ok(maxFrameBytes <= FILE_STATUS_LIMITS.maxFrameBytes);
  assert.equal(obsPostCatalog - obsPreCatalog, 0, '0 extra catalog snapshot pages during status traffic');
  assert.equal(m.documentWrites, 0, '0 document writes');
  assert.equal(m.subscriberQueueOverflows, 0);
  for (const frame of obsPost) assertNoPrivateLeak(frame, '10k observer frame');

  console.log(
    `BENCH-WIN-TS 10000 cards: docLoads=${m.documentLoads} docWrites=${m.documentWrites} ` +
    `deliver5000=${deliverMs.toFixed(1)}ms deltaFrames=${deltaFrames.length} ` +
    `maxFrameB=${maxFrameBytes} totalB=${totalBytes} maxQueueF=${m.maxSubscriberQueueFrames} ` +
    `maxQueueB=${m.maxSubscriberQueueBytes}`,
  );
});

test('startNativeSpaceHostWithDeps wires file status IPC commands and isolates stale session', async t => {
  const spaceId = 'space-native-fs';
  const calls: Array<{ cmd: string; args?: Record<string, unknown> }> = [];
  const fake = createFakeHostFileStatusPolicy({
    spaceId,
    organizerId: 'org-1',
    items: [{ itemId: 'org-f1', ownerId: 'org-1', contentVersion: 'v1', kind: 'file', sizeBytes: 10 }],
  });
  let emitHost: ((ev: SpaceHostEvent) => void) | undefined;
  const deps: NativeSpaceHostDeps = {
    isDev: true,
    listen: async () => () => {},
    invoke: async <T>(cmd: string, args?: Record<string, unknown>): Promise<T> => {
      calls.push({ cmd, args });
      if (cmd === 'spaces_host_file_status_open') return fake.policy.openSession(args as any) as Promise<T>;
      if (cmd === 'spaces_host_file_status_close') return fake.policy.closeSession(args as any) as Promise<T>;
      if (cmd === 'spaces_host_file_status_sync_catalog') return fake.policy.syncCatalog(args as any) as Promise<T>;
      if (cmd === 'spaces_host_file_status_subscribe') return fake.policy.subscribe(args as any) as Promise<T>;
      if (cmd === 'spaces_host_file_status_disconnect_peer') return fake.policy.disconnectPeer(args as any) as Promise<T>;
      if (cmd === 'spaces_host_file_status_report') return fake.policy.report(args as any) as Promise<T>;
      if (cmd === 'spaces_host_file_status_invalidate') return fake.policy.invalidate(args as any) as Promise<T>;
      if (cmd === 'spaces_host_file_status_invalidate_organizer') return fake.policy.invalidateOrganizer(args as any) as Promise<T>;
      if (cmd === 'spaces_host_file_status_reverify_organizer_begin') return fake.policy.beginOrganizerReverify(args as any) as Promise<T>;
      if (cmd === 'spaces_host_file_status_reverify_organizer_run') return fake.policy.runOrganizerReverify(args as any) as Promise<T>;
      return undefined as T;
    },
    startHost: async (_sp, _pol, notify) => {
      emitHost = notify;
      return { close() {}, decide: async () => {}, revoke() {}, offer() {}, sendIce() {} };
    },
  };
  const handle = await startNativeSpaceHostWithDeps(spaceId, () => {}, {}, deps);
  t.after(handle.close);
  emitHost!({ type: 'ready', inviteUrl: 'https://dd.denbych.com/space/x?i=y#z', pin: '1234', iceServers: [] });
  await tick();
  await handle.reverifyOrganizerFiles();
  assert.equal(handle.fileStatus('org-f1')?.isOriginalVerified, true);
  assert.equal(handle.fileStatus('org-f1')?.canStartTransfer, false);
  assert.ok(calls.some(c => c.cmd === 'spaces_host_file_status_open'));
  assert.ok(calls.some(c => c.cmd === 'spaces_host_file_status_reverify_organizer_begin'));
  assert.ok(calls.some(c => c.cmd === 'spaces_host_file_status_reverify_organizer_run'));
  handle.close();
  assert.equal(handle.fileStatus('org-f1'), null);
  assert.ok(calls.some(c => c.cmd === 'spaces_host_file_status_close'));
});

test('Slow subscriber 512 KiB byte-overflow triggers snapshot recovery before 64-frame cap', async t => {
  const spaceId = 'space-byte-overflow';
  const orgId = 'dev-org';
  const ownerId = 'dev-owner';
  const obsId = 'dev-obs';
  const items = Array.from({ length: 4000 }, (_, i) => ({
    itemId: `f-${i}`, ownerId, contentVersion: 'v1', kind: 'file' as const, sizeBytes: 128,
  }));
  const fake = createFakeHostFileStatusPolicy({ spaceId, organizerId: orgId, items });
  fake.setPeerKey(ownerId, 'k-owner');
  fake.setPeerKey(obsId, 'k-obs');
  const peers = new Map<string, { sent: Uint8Array[]; dc: any; pc: any }>();
  let nextPeerId = '';
  const channels = hostCatalogChannels(
    spaceId,
    { offer: () => {}, sendIce: () => {} },
    async () => JSON.stringify({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, file_status_version: 1,
      space_id: spaceId, access_generation: '1', revision: '1', offset: 0,
      space: { title: 'ByteCap', preferred_view: 'board' }, zones: [], items: [],
    }),
    () => {
      const sent: Uint8Array[] = [];
      const dc: any = {
        readyState: 'open', bufferedAmount: 0, bufferedAmountLowThreshold: 0, onbufferedamountlow: null,
        send(d: Uint8Array) { sent.push(d instanceof Uint8Array ? d : new Uint8Array(d)); },
        close() { this.readyState = 'closed'; },
      };
      const pc: any = {
        sctp: { maxMessageSize: 32768 },
        createDataChannel() { return dc; },
        async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
        async setLocalDescription(d: any) { this.localDescription = d; },
        async setRemoteDescription(d: any) { this.remoteDescription = d; },
        async addIceCandidate() {},
        close() {},
      };
      peers.set(nextPeerId, { sent, dc, pc });
      return pc;
    },
    undefined, undefined, undefined, undefined, undefined, undefined,
    fake.policy,
  );
  t.after(channels.close);
  channels.handle({ type: 'ready', inviteUrl: 'https://dd.denbych.com/space/x?i=y#z', pin: '1234', iceServers: [] });
  await tick();

  const connect = async (id: string, key: string) => {
    nextPeerId = id;
    channels.handle({ type: 'admitted', peerId: id, role: 'member', publicKeyB64: key });
    channels.handle({ type: 'answer', peerId: id, sdp: 'v=0' });
    await tick();
    const p = peers.get(id)!;
    p.dc.onopen();
    await p.dc.onmessage({ data: toBuf({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
    const sub = encodeSubscribeFrame('1')!;
    await p.dc.onmessage({ data: sub.buffer.slice(sub.byteOffset, sub.byteOffset + sub.byteLength) });
    await new Promise(r => setTimeout(r, 20));
    return p;
  };
  const ownerP = await connect(ownerId, 'k-owner');
  const obsP = await connect(obsId, 'k-obs');
  const sess = ownerP.sent.map(d => decodeSessionFrame(d)).find(Boolean)!;

  // Hold obsP above highWater and send 40 large (~14 KiB) delta bursts -> > 512 KiB in < 64 frames!
  obsP.dc.bufferedAmount = FILE_STATUS_LIMITS.transportHighWaterBytes + 1;
  const obsBefore = obsP.sent.length;
  for (let b = 0; b < 40; b += 1) {
    const start = b * 100;
    const reports = Array.from({ length: 100 }, (_, j) => ({
      item_id: `f-${start + j}`,
      content_version: 'v1',
      check_sequence: '1',
      health: 'available' as const,
      checked_at_ms: 1735400000000,
    }));
    const rf = encodeReportFrame({
      space_id: spaceId, access_generation: '1', check_session_id: sess.check_session_id, reports,
    })!;
    await ownerP.dc.onmessage({ data: rf.buffer.slice(rf.byteOffset, rf.byteOffset + rf.byteLength) });
  }
  await new Promise(r => setTimeout(r, 30));
  const m = channels.fileStatusMetrics();
  assert.ok(m.subscriberQueueOverflows > 0, 'byte limit must overflow before 64-frame cap');
  assert.ok(m.maxSubscriberQueueBytes <= FILE_STATUS_LIMITS.maxSubscriberQueueBytes);
  obsP.dc.bufferedAmount = 0;
  obsP.dc.onbufferedamountlow?.();
  await tick();
  const recovery = obsP.sent.slice(obsBefore).map(d => decodeSnapshotFrame(d)).filter(Boolean);
  assert.ok(recovery.length >= 1, 'byte overflow must recover via snapshot on drain');
});

test('Delayed stale subscribe and runOrganizerReverify IPC after close/replace have zero effect', async t => {
  const spaceId = 'space-delayed-ipc';
  const orgId = 'dev-org';
  const obsId = 'dev-obs';
  const fake = createFakeHostFileStatusPolicy({
    spaceId,
    organizerId: orgId,
    items: [{ itemId: 'org-f1', ownerId: orgId, contentVersion: 'v1', kind: 'file', sizeBytes: 10 }],
  });
  let resolveDelayedSub: ((r: FileStatusSubscribeResult) => void) | undefined;
  let resolveDelayedReverify: (() => void) | undefined;
  let subCalls = 0;
  const wrappedPolicy: FileStatusPolicy = {
    ...fake.policy,
    async subscribe(req) {
      subCalls += 1;
      const real = await fake.policy.subscribe(req);
      if (subCalls === 1) {
        return await new Promise<FileStatusSubscribeResult>(resolve => {
          resolveDelayedSub = () => resolve(real);
        });
      }
      return real;
    },
  };
  fake.setDelayNextReverify(() => new Promise<void>(resolve => { resolveDelayedReverify = resolve; }));

  const peers = new Map<string, { sent: Uint8Array[]; dc: any; pc: any }>();
  let nextId = '';
  const channels = hostCatalogChannels(
    spaceId,
    { offer: () => {}, sendIce: () => {} },
    async () => JSON.stringify({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, file_status_version: 1,
      space_id: spaceId, access_generation: '1', revision: '1', offset: 0,
      space: { title: 'Delay', preferred_view: 'board' }, zones: [], items: [],
    }),
    () => {
      const sent: Uint8Array[] = [];
      const dc: any = {
        readyState: 'open', bufferedAmount: 0, bufferedAmountLowThreshold: 0, onbufferedamountlow: null,
        send(d: Uint8Array) { sent.push(d instanceof Uint8Array ? d : new Uint8Array(d)); },
        close() { this.readyState = 'closed'; },
      };
      const pc: any = {
        sctp: { maxMessageSize: 32768 },
        createDataChannel() { return dc; },
        async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
        async setLocalDescription(d: any) { this.localDescription = d; },
        async setRemoteDescription(d: any) { this.remoteDescription = d; },
        async addIceCandidate() {},
        close() {},
      };
      peers.set(nextId, { sent, dc, pc });
      return pc;
    },
    undefined, undefined, undefined, undefined, undefined, undefined,
    wrappedPolicy,
  );
  t.after(channels.close);
  channels.handle({ type: 'ready', inviteUrl: 'https://dd.denbych.com/space/x?i=y#z', pin: '1234', iceServers: [] });
  await tick();

  nextId = obsId;
  channels.handle({ type: 'admitted', peerId: obsId, role: 'viewer', publicKeyB64: 'k1' });
  channels.handle({ type: 'answer', peerId: obsId, sdp: 'v=0' });
  await tick();
  const obs1 = peers.get(obsId)!;
  obs1.dc.onopen();
  await obs1.dc.onmessage({ data: toBuf({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
  const sub = encodeSubscribeFrame('1')!;
  void obs1.dc.onmessage({ data: sub.buffer.slice(sub.byteOffset, sub.byteOffset + sub.byteLength) });
  await new Promise(r => setTimeout(r, 15));

  // Disconnect obs1 and close host while both subscribe & reverify IPCs are still pending!
  const sentAtClose = obs1.sent.length;
  channels.handle({ type: 'left', peerId: obsId });
  channels.close();
  resolveDelayedSub?.({} as FileStatusSubscribeResult);
  resolveDelayedReverify?.();
  await new Promise(r => setTimeout(r, 20));
  assert.equal(obs1.sent.length, sentAtClose, 'late subscribe must not emit frames to disconnected peer');
  assert.equal(channels.fileStatus('org-f1'), null, 'late reverify after close must not repopulate state');
});

test('Guest batch verification sends chunk in one IPC and discards hanging check after fingerprint swap', async t => {
  const spaceId = 'space-guest-fp-swap';
  const bus = new EventEmitter();
  const outgoing = on(bus, 'outgoing');
  const next = async () => (await outgoing.next()).value[0];
  const socket: any = { send: (raw: string) => bus.emit('outgoing', JSON.parse(raw)), close() {} };
  const incoming = (msg: unknown) => socket.onmessage({ data: JSON.stringify(msg) });
  const sentToHost: Uint8Array[] = [];
  const peer: any = {
    sctp: { maxMessageSize: 8192 },
    async setRemoteDescription() {},
    async addIceCandidate() {},
    async createAnswer() { return { type: 'answer', sdp: 'v=0' }; },
    async setLocalDescription(d: any) { this.localDescription = d; },
    close() {},
  };

  let admittedId = '';
  let currentFp = '1'.repeat(64);
  const batchSizes: number[] = [];
  let resolveBatch: ((v: any) => void) | undefined;
  const verifier = createTauriSpaceGuestOwnerVerifier(
    'placeholder',
    async <T>(cmd: string, args?: Record<string, unknown>): Promise<T> => {
      if (cmd === 'spaces_guest_binding_fingerprints') {
        const ids = (args?.itemIds as string[]) ?? [];
        const out: Record<string, string> = {};
        for (const id of ids) out[id] = currentFp;
        return out as T;
      }
      if (cmd === 'spaces_guest_verify_owned_files') {
        const items = (args?.items as Array<{ item_id: string; content_version: string; check_sequence: string }>) ?? [];
        batchSizes.push(items.length);
        return await new Promise<T>(resolve => {
          resolveBatch = resolve as (v: any) => void;
        });
      }
      return undefined as T;
    },
  );
  assert.equal(verifier.batchVerification, true, 'Tauri verifier must enable batch verification');
  // Proxy deviceId to match generated join deviceId.
  const dynamicVerifier: SpaceGuestOwnerVerifier = {
    ...verifier,
    get deviceId() { return admittedId; },
  };

  const guest = connectSpaceGuest(
    `https://dd.denbych.com/space/${spaceId}?i=demo#${randomBytes(32).toString('base64url')}`,
    'BatchGuest', '0042', () => {}, () => peer, () => socket,
    { ownerVerifier: dynamicVerifier },
  );
  t.after(guest.close);

  incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
  admittedId = (await next()).deviceId;
  incoming({ type: 'SPACE_JOIN_PENDING', peerId: admittedId, iceServers: [] });
  incoming({ type: 'SPACE_ADMITTED', peerId: admittedId, role: 'member', organizerDeviceId: 'org', organizerPublicKeyB64: 'org-k' });
  incoming({ type: 'SPACE_OFFER', fromPeerId: 'org', sdp: 'v=0' });
  await next();

  const dc: any = {
    label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null, readyState: 'open',
    close() { this.readyState = 'closed'; },
    send(d: Uint8Array) { sentToHost.push(d instanceof Uint8Array ? d : new Uint8Array(d)); },
  };
  peer.ondatachannel({ channel: dc });
  dc.onmessage({ data: toBuf({
    type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, file_status_version: 1,
    space_id: spaceId, access_generation: '1', revision: '1', offset: 0,
    space: { title: 'Batch', preferred_view: 'board' }, zones: [],
    items: [
      { item_id: 'b-1', author_device_id: admittedId, title: '1.bin', kind: 'file', file_size_bytes: 10, item_revision: '1', access_generation: '1' },
      { item_id: 'b-2', author_device_id: admittedId, title: '2.bin', kind: 'file', file_size_bytes: 20, item_revision: '1', access_generation: '1' },
    ],
  }) });
  await tick();
  dc.onmessage({ data: toBuf({ type: FILE_STATUS_TYPES.SESSION, file_status_version: 1, space_id: spaceId, access_generation: '1', check_session_id: 'fchk-b1' }) });
  dc.onmessage({ data: toBuf({
    type: FILE_STATUS_TYPES.SNAPSHOT, file_status_version: 1, space_id: spaceId, access_generation: '1',
    snapshot_id: '1', status_seq: '1', page_index: 0, total_pages: 1,
    entries: [
      { item_id: 'b-1', content_version: 'v1', effective_availability: 'owner_offline', verification_state: 'pending', reason: 'verification_pending' },
      { item_id: 'b-2', content_version: 'v1', effective_availability: 'owner_offline', verification_state: 'pending', reason: 'verification_pending' },
    ],
  }) });
  await new Promise(r => setTimeout(r, 20));
  assert.deepEqual(batchSizes, [2], 'both pending items must be sent in ONE batched IPC call');

  // Relink swaps binding fingerprint while check is in flight -> stale report MUST be discarded!
  currentFp = '2'.repeat(64);
  resolveBatch!([
    { item_id: 'b-1', content_version: 'v1', check_sequence: '1', health: 'available', checked_at_ms: 1735400000000, binding_fingerprint: '1'.repeat(64) },
    { item_id: 'b-2', content_version: 'v1', check_sequence: '1', health: 'available', checked_at_ms: 1735400000000, binding_fingerprint: '1'.repeat(64) },
  ]);
  await new Promise(r => setTimeout(r, 20));
  const reports = sentToHost.map(d => decodeReportFrame(d, 8192)).filter(Boolean);
  assert.equal(reports.length, 0, 'stale report after binding fingerprint change must be discarded');
});

test('direct host binds signed grants to peers, renews guest links, redeems organizer proof and drops stale IPC', async t => {
  const spaceId = 'room-direct';
  const makeIdentity = async (id: string) => {
    const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign', 'verify']);
    const key = Buffer.from(await crypto.subtle.exportKey('raw', pair.publicKey)).toString('base64url');
    const sign = async (text: string) => Buffer.from(await crypto.subtle.sign(
      { name: 'ECDSA', hash: 'SHA-256' }, pair.privateKey, enc.encode(text))).toString('base64url');
    return { id, key, sign };
  };
  const [a, b, c, d] = await Promise.all(['org', 'owner', 'requester', 'observer'].map(makeIdentity));
  const items = [a, b].map(p => ({ itemId: p.id + '-file', ownerId: p.id, contentVersion: 'v1', kind: 'file' as const }));
  const fake = createFakeHostFileStatusPolicy({ spaceId, organizerId: a.id, items });
  const sdp = 'v=0\r\na=fingerprint:sha-256 00\r\n';
  const pcs: any[] = [];
  const makePeer = () => {
    const sent: any[] = [];
    const dc: any = {
      readyState: 'open', bufferedAmount: 0, ordered: true,
      send: (bytes: Uint8Array) => sent.push(parseBytes(bytes)),
      close() { this.readyState = 'closed'; },
    };
    const pc: any = {
      dc, sent, sctp: { maxMessageSize: 32768 },
      createDataChannel(label: string) { dc.label = label; return dc; },
      async createOffer() { return { type: 'offer', sdp }; },
      async createAnswer() { return { type: 'answer', sdp }; },
      async setLocalDescription(desc: object) { this.localDescription = desc; },
      async setRemoteDescription(desc: object) { this.remoteDescription = desc; },
      async addIceCandidate() {},
      close() { this.closed = true; },
    };
    pcs.push(pc);
    return pc;
  };
  let seq = 0, redeemed = 0, corrupt = false;
  let block: Promise<void> | undefined;
  const channels = hostCatalogChannels(spaceId, { offer() {}, sendIce() {} },
    async () => JSON.stringify({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, file_status_version: 1, transfer_control_version: 1,
      direct_link_version: 1, space_id: spaceId, access_generation: '1', zones: [], items: [], revision: '1', offset: 0,
    }), makePeer, undefined, undefined, undefined, undefined, undefined, undefined, fake.policy, {
      organizer: () => ({ organizerDeviceId: a.id, organizerPublicKeyB64: a.key, expiresAtMs: null }),
      owner: async ({ itemId }) => ({ ownerId: items.find(i => i.itemId === itemId)!.ownerId }),
      async issue(req) {
        await block;
        const now = Date.now();
        const grant = {
          grant_id: 'g-' + ++seq, space_id: spaceId, access_generation: req.accessGeneration,
          organizer_device_id: a.id, requester_device_id: req.requesterId, owner_device_id: req.ownerId,
          item_id: req.itemId, content_version: req.contentVersion, transfer_id: req.transferId,
          issued_at_ms: String(now), expires_at_ms: String(now + 120000),
        };
        const signature = await (corrupt ? c : a).sign('DownDone-Space-Grant-v1\0' + Object.values(grant).join('|'));
        return { ...grant, signature_b64: signature };
      },
      sign: async ({ grant, kind, payload, mid }) =>
        a.sign(JSON.stringify(['dd-space-direct-v1', grant.signature_b64, a.id, kind, payload, mid ?? ''])),
      async redeem({ peerDeviceId, grant }) {
        assert.equal(grant.owner_device_id, a.id);
        assert.equal(peerDeviceId, c.id);
        redeemed++;
      },
    });
  t.after(channels.close);
  channels.handle({ type: 'ready', inviteUrl: '', pin: '', iceServers: [] });
  await channels.reverifyOrganizerFiles();
  const control = (name: string, fields = {}) => ({ type: 'SPACE_TRANSFER_' + name, transfer_control_version: 1, ...fields });
  const join = async (peer: typeof b, optIn = true) => {
    channels.handle({ type: 'admitted', peerId: peer.id, publicKeyB64: peer.key, role: 'member' });
    channels.handle({ type: 'answer', peerId: peer.id, sdp });
    await tick();
    const { dc, sent } = pcs.at(-1);
    dc.onopen();
    const send = (frame: object) => dc.onmessage({ data: toBuf(frame) });
    await send({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 });
    await send(parseBytes(encodeSubscribeFrame('1')!));
    if (optIn) {
      await send(control('SUBSCRIBE'));
      await send(control('DIRECT_SUBSCRIBE'));
    }
    return { send, sent, dc };
  };
  const owner = await join(b);
  const requester = await join(c);
  const observer = await join(d, false);
  const session = owner.sent.find((x: any) => x.type === FILE_STATUS_TYPES.SESSION);
  const report = (sequence: string) => owner.send(parseBytes(encodeReportFrame({
    space_id: spaceId, access_generation: '1', check_session_id: session.check_session_id,
    reports: [{ item_id: 'owner-file', content_version: 'v1', check_sequence: sequence, health: 'available', checked_at_ms: Date.now() }],
  })!));
  await report('1');
  const ask = (id: string, item = 'owner-file') =>
    control('REQUEST', { transfer_id: id, item_id: item, content_version: 'v1' });
  await observer.send(ask('legacy'));
  await requester.send({ ...ask('malformed'), local_path: 'private' });
  assert.equal(seq, 0);
  corrupt = true;
  await requester.send(ask('bad-signature'));
  assert.equal(channels.activeTransferGrants().length, 0);
  corrupt = false;
  await requester.send(ask('xfer-1'));
  await requester.send(ask('xfer-1'));
  const [g] = channels.activeTransferGrants();
  assert.equal(g.transfer_id, 'xfer-1');
  assert.equal(seq, 2);
  assert.equal(owner.sent.at(-1).peer_device_id, c.id);
  assert.equal(requester.sent.at(-1).peer_device_id, b.id);
  assert.equal(observer.sent.some((x: any) => x.type.startsWith('SPACE_TRANSFER_')), false);
  assert.deepEqual(channels.readyTransferIds(), []);
  assert.equal(pcs.length, 3, 'no organizer direct link for two guests');
  const signal = async (peer: typeof c, grant: typeof g, kind: string) => ({
    type: 'SPACE_TRANSFER_SIGNAL', transfer_id: grant.transfer_id, grant_id: grant.grant_id, kind, payload: sdp,
    signature_b64: await peer.sign(JSON.stringify(['dd-space-direct-v1', grant.signature_b64, peer.id, kind, sdp, ''])),
  });
  const offer = await signal(c, g, 'offer');
  await requester.send(await signal(d, g, 'offer'));
  assert.equal(owner.sent.at(-1).type, 'SPACE_TRANSFER_CONNECT');
  await requester.send(offer);
  assert.deepEqual(owner.sent.at(-1), offer);
  const answer = await signal(b, g, 'answer');
  await owner.send(answer);
  assert.deepEqual(requester.sent.at(-1), answer);
  const renew = control('RENEW', { transfer_id: g.transfer_id, grant_id: g.grant_id });
  await requester.send(renew);
  assert.equal(seq, 2, 'early renewal ignored');
  const now = Date.now;
  try {
    Date.now = () => Number(g.expires_at_ms) - 19_999;
    await owner.send(renew);
    assert.equal(seq, 2, 'only requester may renew');
    await requester.send(renew);
    const [replacement] = channels.activeTransferGrants();
    assert.equal(replacement.transfer_id, g.transfer_id);
    assert.notEqual(replacement.grant_id, g.grant_id);
    await requester.send(offer);
    assert.equal(owner.sent.at(-1).type, 'SPACE_TRANSFER_CONNECT', 'old SDP not relayed');
    await owner.send(parseBytes(encodeInvalidateFrame({
      space_id: spaceId, access_generation: '1', check_session_id: session.check_session_id,
      items: [{ item_id: 'owner-file', min_check_sequence: '2' }],
    })!));
    assert.deepEqual(channels.activeTransferGrants(), []);
  } finally { Date.now = now; }

  const until = async (fn: () => boolean) => {
    for (let i = 0; i < 200 && !fn(); i++) await new Promise(r => setTimeout(r, 5));
    assert.ok(fn(), 'direct state timed out');
  };
  await requester.send(ask('org-xfer', 'org-file'));
  const [local] = channels.activeTransferGrants();
  await requester.send(await signal(c, local, 'offer'));
  const pc = pcs.at(-1);
  await until(() => pc.localDescription?.type === 'answer');
  pc.dc.label = 'downdone-space-direct-v1';
  pc.ondatachannel({ channel: pc.dc });
  await until(() => pc.sent.length > 0);
  const challenge = crypto.randomUUID();
  const proof = await c.sign(JSON.stringify(['dd-space-direct-v1', local.signature_b64, c.id, 'proof', pc.sent[0][1], challenge]));
  pc.dc.onmessage({ data: toBuf(['challenge', challenge]) });
  pc.dc.onmessage({ data: toBuf(['proof', proof]) });
  await until(() => channels.readyTransferIds().includes('org-xfer'));
  assert.equal(redeemed, 1);
  channels.cancelTransfer('org-xfer');
  assert.equal(pc.closed, true);
  await report('2');
  const [id1, id2] = await Promise.all([channels.requestTransfer('owner-file'), channels.requestTransfer('owner-file')]);
  assert.ok(id1 && id1 === id2);
  await until(() => owner.sent.at(-1).kind === 'offer');
  channels.cancelTransfer(id1);
  const gate = Promise.withResolvers<void>();
  block = gate.promise;
  const delayed = requester.send(ask('pending'));
  await tick();
  channels.remove(c.id);
  gate.resolve();
  await delayed;
  assert.deepEqual(channels.activeTransferGrants(), []);
});
