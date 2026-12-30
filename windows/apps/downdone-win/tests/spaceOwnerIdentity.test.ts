import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, createSign, generateKeyPairSync, randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { EventEmitter, on } from 'node:events';
import {
  connectSpaceGuest,
  createTauriSpaceGuestAdapter,
  type GuestChannelEvent,
  type SpaceGuestNativeAdapter,
} from '../src/p2p/spaceGuestChannel.ts';
import { joinSpaceGuest } from '../src/p2p/spaceGuest.ts';
import {
  FILE_STATUS_TYPES,
  decodeReportFrame,
} from '../../../../Server/signaling/public/assets/space-file-status.js';
import { canonicalOperationBytes } from '../../../../Server/signaling/public/assets/space-join.js';

const tick = () => new Promise<void>(resolve => setImmediate(resolve));
const enc = new TextEncoder();
const toBuf = (obj: unknown): ArrayBuffer => {
  const bytes = enc.encode(JSON.stringify(obj));
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
};

function makeP256Identity(deviceId: string) {
  const { publicKey, privateKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
  const jwk = publicKey.export({ format: 'jwk' });
  assert.ok(jwk.x && jwk.y);
  const publicKeyB64 = Buffer.concat([
    Buffer.from([0x04]),
    Buffer.from(jwk.x, 'base64url'),
    Buffer.from(jwk.y, 'base64url'),
  ]).toString('base64url');
  return {
    deviceId,
    publicKeyB64,
    sign(message: string | Uint8Array) {
      const signer = createSign('SHA256');
      signer.update(typeof message === 'string' ? Buffer.from(message, 'utf8') : message);
      return signer.sign({ key: privateKey, dsaEncoding: 'ieee-p1363' }).toString('base64url');
    },
    publicKey,
  };
}

function makeFakeNativeGuestAdapter(options: {
  identity: ReturnType<typeof makeP256Identity>;
  trust?: { organizerDeviceId: string; organizerPublicKeyB64: string; revoked?: boolean };
  fingerprintError?: boolean;
  verifyError?: boolean;
  currentFp?: () => string;
  onVerify?: (items: any[]) => any[];
  onFpCall?: () => void;
}) {
  let trust = options.trust ? { ...options.trust } : undefined;
  let sessionSeq = 0;
  const sessions = new Map<string, {
    spaceId: string;
    role?: 'member' | 'viewer';
    nonce?: string;
    purpose: 'enroll' | 'resume';
    inviteId: string;
    boundFs?: { gen: string; sessId: string };
    orgId?: string;
    orgKey?: string;
  }>();
  let endedReasons: string[] = [];

  const adapter: SpaceGuestNativeAdapter = {
    async beginSession(req) {
      if (req.mode === 'auto') {
        if (!trust || trust.revoked) return { route: 'temporary_guest' };
        const id = `gs-${++sessionSeq}`;
        sessions.set(id, { spaceId: req.spaceId, purpose: 'resume', inviteId: 'resume', orgId: trust.organizerDeviceId, orgKey: trust.organizerPublicKeyB64 });
        return {
          route: 'trusted_resume',
          guestSessionId: id,
          deviceId: options.identity.deviceId,
          publicKeyB64: options.identity.publicKeyB64,
          organizerDeviceId: trust.organizerDeviceId,
          organizerPublicKeyB64: trust.organizerPublicKeyB64,
        };
      }
      if (req.mode === 'resume') {
        if (!trust || trust.revoked) throw new Error('UNTRUSTED_SPACE');
        const id = `gs-${++sessionSeq}`;
        sessions.set(id, { spaceId: req.spaceId, purpose: 'resume', inviteId: 'resume', orgId: trust.organizerDeviceId, orgKey: trust.organizerPublicKeyB64 });
        return {
          route: 'trusted_resume',
          guestSessionId: id,
          deviceId: options.identity.deviceId,
          publicKeyB64: options.identity.publicKeyB64,
          organizerDeviceId: trust.organizerDeviceId,
          organizerPublicKeyB64: trust.organizerPublicKeyB64,
        };
      }
      const id = `gs-${++sessionSeq}`;
      sessions.set(id, { spaceId: req.spaceId, purpose: 'enroll', inviteId: req.inviteId || '' });
      return {
        route: 'trusted_enroll',
        guestSessionId: id,
        deviceId: options.identity.deviceId,
        publicKeyB64: options.identity.publicKeyB64,
      };
    },
    async signJoin(req) {
      const s = sessions.get(req.guestSessionId);
      assert.ok(s && s.spaceId === req.spaceId && s.inviteId === req.inviteId);
      s.nonce = req.nonce;
      const msg = `dd-space-device-v1:${s.purpose}:${s.spaceId}:${s.inviteId}:${req.nonce}:${options.identity.deviceId}:${options.identity.publicKeyB64}`;
      return { signature: options.identity.sign(msg) };
    },
    async confirmAdmission(req) {
      const s = sessions.get(req.guestSessionId);
      assert.ok(s && s.spaceId === req.spaceId);
      if (s.orgId && (s.orgId !== req.organizerDeviceId || s.orgKey !== req.organizerPublicKeyB64)) {
        sessions.delete(req.guestSessionId);
        throw new Error('ORGANIZER_MISMATCH');
      }
      s.role = req.role;
      s.orgId = req.organizerDeviceId;
      s.orgKey = req.organizerPublicKeyB64;
      trust = { organizerDeviceId: req.organizerDeviceId, organizerPublicKeyB64: req.organizerPublicKeyB64, revoked: false };
    },
    async signAnswer(req) {
      const s = sessions.get(req.guestSessionId);
      assert.ok(s && s.nonce && s.spaceId === req.spaceId);
      const msg = `dd-space-answer-v1:${s.spaceId}:${s.nonce}:${options.identity.deviceId}:${req.sdp}`;
      return { signature: options.identity.sign(msg) };
    },
    async signMove(req) {
      const s = sessions.get(req.guestSessionId);
      assert.ok(s && s.role === 'member');
      const opId = `op-${++sessionSeq}`;
      const payload_json = JSON.stringify({
        board_position: { x: req.x, y: req.y, width: req.width, height: req.height, z_index: req.zIndex },
      });
      const created_at_ms = Date.now();
      const canonical = await canonicalOperationBytes({
        op_id: opId,
        space_id: req.spaceId,
        author_device_id: options.identity.deviceId,
        base_item_revision: req.baseItemRevision,
        action: 'move_item',
        target_item_id: req.itemId,
        access_generation: req.accessGeneration,
        created_at_ms,
        payload_json,
      });
      const signature_b64 = options.identity.sign(canonical);
      const operation = JSON.stringify({
        op_id: opId,
        space_id: req.spaceId,
        author_device_id: options.identity.deviceId,
        action: 'move_item',
        target_item_id: req.itemId,
        created_at_ms,
        payload_json,
        signature_b64,
      }).slice(0, -1) + `,"base_item_revision":${req.baseItemRevision},"access_generation":${req.accessGeneration}}`;
      const env = req.dragToken ? { type: 'SPACE_MOVE', operation, drag_token: req.dragToken } : { type: 'SPACE_MOVE', operation };
      return { id: opId, frameJson: JSON.stringify(env) };
    },
    async signZoneCommand(req) {
      const s = sessions.get(req.guestSessionId);
      assert.ok(s && s.role === 'member');
      const opId = `op-z-${++sessionSeq}`;
      const payload_json = `{"zone_id":${JSON.stringify(req.zoneId)},"base_zone_revision":${req.baseZoneRevision},"world_origin":${JSON.stringify(req.worldOrigin)}}`;
      const created_at_ms = Date.now();
      const canonical = await canonicalOperationBytes({
        op_id: opId,
        space_id: req.spaceId,
        author_device_id: options.identity.deviceId,
        base_item_revision: req.baseItemRevision,
        action: req.action,
        target_item_id: req.targetItemId ?? '',
        access_generation: req.accessGeneration,
        created_at_ms,
        payload_json,
      });
      const signature_b64 = options.identity.sign(canonical);
      const operation = JSON.stringify({
        op_id: opId,
        space_id: req.spaceId,
        author_device_id: options.identity.deviceId,
        action: req.action,
        created_at_ms,
        payload_json,
        signature_b64,
      }).slice(0, -1) + `,"base_item_revision":${req.baseItemRevision},"access_generation":${req.accessGeneration}}`;
      const env = req.dragToken
        ? { type: 'SPACE_ZONE_COMMAND', operation, drag_token: req.dragToken }
        : { type: 'SPACE_ZONE_COMMAND', operation };
      return {
        id: opId,
        frameJson: JSON.stringify(env),
        spaceId: req.spaceId,
        deviceId: options.identity.deviceId,
        publicKeyB64: options.identity.publicKeyB64,
        accessGeneration: req.accessGeneration,
      };
    },
    async bindFileStatusSession(req) {
      const s = sessions.get(req.guestSessionId);
      assert.ok(s);
      s.boundFs = { gen: req.accessGeneration, sessId: req.checkSessionId };
      return { epoch: 2 };
    },
    async endSession(req) {
      endedReasons.push(req.reason || '');
      const s = sessions.get(req.guestSessionId);
      sessions.delete(req.guestSessionId);
      if (req.reason === 'SPACE_ACCESS_DENIED' && s && trust) trust.revoked = true;
    },
    createOwnerVerifier({ guestSessionId, deviceId }) {
      assert.equal(deviceId, options.identity.deviceId);
      return {
        deviceId,
        batchVerification: true,
        async getBindingFingerprints(_sp, ids) {
          options.onFpCall?.();
          if (options.fingerprintError) throw new Error('STORE_IO_ERROR');
          if (!sessions.has(guestSessionId)) throw new Error('SESSION_NOT_FOUND');
          const fp = options.currentFp ? options.currentFp() : 'c'.repeat(64);
          return Object.fromEntries(ids.map(id => [id, fp]));
        },
        async verifyOwnedFiles({ items }) {
          if (options.verifyError) throw new Error('RUST_UNAVAILABLE');
          if (!sessions.has(guestSessionId)) throw new Error('SESSION_NOT_FOUND');
          if (options.onVerify) return options.onVerify(items);
          const fp = options.currentFp ? options.currentFp() : 'c'.repeat(64);
          return items.map(item => ({
            item_id: item.item_id,
            content_version: item.content_version,
            check_sequence: item.check_sequence,
            health: 'available' as const,
            checked_at_ms: 1735400000000,
            binding_fingerprint: fp,
          }));
        },
      };
    },
  };

  return { adapter, getTrust: () => trust, endedReasons };
}

test('FIXED: trusted enroll uses pre-known persistent owner identity and verifies owned file', async t => {
  const spaceId = 'space-owner-fixed-1';
  const owner = makeP256Identity('11111111-2222-4333-8444-555555555555');
  const org = makeP256Identity('aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee');
  let verifyCalls = 0;
  const fake = makeFakeNativeGuestAdapter({
    identity: owner,
    onVerify: items => {
      verifyCalls += 1;
      return items.map(item => ({
        item_id: item.item_id,
        content_version: item.content_version,
        check_sequence: item.check_sequence,
        health: 'available' as const,
        checked_at_ms: 1735400000000,
        binding_fingerprint: 'c'.repeat(64),
      }));
    },
  });

  const bus = new EventEmitter();
  const outgoing = on(bus, 'outgoing');
  const nextOut = async () => (await outgoing.next()).value[0];
  const socket: any = { send: (raw: string) => bus.emit('outgoing', JSON.parse(raw)), close() {} };
  const incoming = (msg: unknown) => socket.onmessage({ data: JSON.stringify(msg) });
  const sentToHost: Uint8Array[] = [];
  const events: GuestChannelEvent[] = [];
  const peer: any = {
    sctp: { maxMessageSize: 8192 },
    async setRemoteDescription() {},
    async addIceCandidate() {},
    async createAnswer() { return { type: 'answer', sdp: 'v=0' }; },
    async setLocalDescription(d: any) { this.localDescription = d; },
    close() {},
  };

  const invite = `https://dd.denbych.com/space/${spaceId}?i=demo#${randomBytes(32).toString('base64url')}`;
  const guest = connectSpaceGuest(
    invite,
    'OwnerWin',
    '0042',
    e => events.push(e),
    () => peer,
    () => socket,
    { nativeGuest: fake.adapter, identityMode: 'enroll' },
  );
  t.after(guest.close);

  incoming({ type: 'CHALLENGE', nonce: 'a'.repeat(64) });
  const joinMsg = await nextOut();
  assert.equal(joinMsg.type, 'SPACE_JOIN');
  assert.equal(joinMsg.deviceId, owner.deviceId);
  assert.equal(joinMsg.publicKeyB64, owner.publicKeyB64);
  assert.equal(joinMsg.isGuest, false);
  assert.equal(joinMsg.membership, 'enroll');
  assert.equal(typeof joinMsg.signature, 'string');

  incoming({ type: 'SPACE_JOIN_PENDING', peerId: owner.deviceId, iceServers: [] });
  incoming({
    type: 'SPACE_ADMITTED',
    peerId: owner.deviceId,
    role: 'member',
    organizerDeviceId: org.deviceId,
    organizerPublicKeyB64: org.publicKeyB64,
  });
  incoming({ type: 'SPACE_OFFER', fromPeerId: org.deviceId, sdp: 'v=0' });
  await nextOut();

  const dc: any = {
    label: 'downdone-space-v1',
    ordered: true,
    maxRetransmits: null,
    maxPacketLifeTime: null,
    readyState: 'open',
    close() { this.readyState = 'closed'; },
    send(d: Uint8Array) { sentToHost.push(d instanceof Uint8Array ? d : new Uint8Array(d)); },
  };
  peer.ondatachannel({ channel: dc });

  dc.onmessage({
    data: toBuf({
      type: 'SPACE_CATALOG_SNAPSHOT',
      catalog_version: 2,
      file_status_version: 1,
      space_id: spaceId,
      access_generation: '1',
      revision: '1',
      offset: 0,
      space: { title: 'Trusted', preferred_view: 'board' },
      zones: [],
      items: [
        {
          item_id: 'owned-file-1',
          author_device_id: owner.deviceId,
          title: 'Report.pdf',
          kind: 'file',
          file_size_bytes: 512,
          item_revision: '1',
          access_generation: '1',
        },
      ],
    }),
  });
  await tick();
  dc.onmessage({
    data: toBuf({
      type: FILE_STATUS_TYPES.SESSION,
      file_status_version: 1,
      space_id: spaceId,
      access_generation: '1',
      check_session_id: 'fchk-fixed-1',
    }),
  });
  dc.onmessage({
    data: toBuf({
      type: FILE_STATUS_TYPES.SNAPSHOT,
      file_status_version: 1,
      space_id: spaceId,
      access_generation: '1',
      snapshot_id: '1',
      status_seq: '1',
      page_index: 0,
      total_pages: 1,
      entries: [
        {
          item_id: 'owned-file-1',
          content_version: 'v1',
          effective_availability: 'owner_offline',
          verification_state: 'pending',
          reason: 'verification_pending',
        },
      ],
    }),
  });
  await new Promise(r => setTimeout(r, 30));

  assert.equal(verifyCalls, 1);
  const reports = sentToHost.map(d => decodeReportFrame(d, 8192)).filter(Boolean);
  assert.equal(reports.length, 1);
  assert.equal(reports[0].reports[0].health, 'available');
  assert.equal(fake.getTrust()?.organizerDeviceId, org.deviceId);
  assert.equal(fake.getTrust()?.organizerPublicKeyB64, org.publicKeyB64);
});

test('auto mode on untrusted invite stays temporary guest without exposing identity or touching FS', async t => {
  const spaceId = 'space-auto-untrusted';
  const owner = makeP256Identity('22222222-2222-4333-8444-555555555555');
  const org = makeP256Identity('bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee');
  let fpCalls = 0;
  let verifyCalls = 0;
  const fake = makeFakeNativeGuestAdapter({
    identity: owner,
    onFpCall: () => { fpCalls += 1; },
    onVerify: () => { verifyCalls += 1; return []; },
  });

  const bus = new EventEmitter();
  const outgoing = on(bus, 'outgoing');
  const nextOut = async () => (await outgoing.next()).value[0];
  const socket: any = { send: (raw: string) => bus.emit('outgoing', JSON.parse(raw)), close() {} };
  const incoming = (msg: unknown) => socket.onmessage({ data: JSON.stringify(msg) });
  const peer: any = {
    sctp: { maxMessageSize: 8192 },
    async setRemoteDescription() {},
    async addIceCandidate() {},
    async createAnswer() { return { type: 'answer', sdp: 'v=0' }; },
    async setLocalDescription(d: any) { this.localDescription = d; },
    close() {},
  };

  const guest = connectSpaceGuest(
    `https://dd.denbych.com/space/${spaceId}?i=demo#${randomBytes(32).toString('base64url')}`,
    'Visitor',
    '1234',
    () => {},
    () => peer,
    () => socket,
    { nativeGuest: fake.adapter, identityMode: 'auto' },
  );
  t.after(guest.close);

  incoming({ type: 'CHALLENGE', nonce: 'b'.repeat(64) });
  const joinMsg = await nextOut();
  assert.notEqual(joinMsg.deviceId, owner.deviceId);
  assert.notEqual(joinMsg.publicKeyB64, owner.publicKeyB64);
  assert.equal(joinMsg.isGuest, true);
  assert.equal('membership' in joinMsg, false);

  incoming({ type: 'SPACE_JOIN_PENDING', peerId: joinMsg.deviceId, iceServers: [] });
  incoming({
    type: 'SPACE_ADMITTED',
    peerId: joinMsg.deviceId,
    role: 'viewer',
    organizerDeviceId: org.deviceId,
    organizerPublicKeyB64: org.publicKeyB64,
  });
  incoming({ type: 'SPACE_OFFER', fromPeerId: org.deviceId, sdp: 'v=0' });
  await nextOut();
  const dc: any = {
    label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null, readyState: 'open',
    close() { this.readyState = 'closed'; }, send() {},
  };
  peer.ondatachannel({ channel: dc });
  dc.onmessage({
    data: toBuf({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, file_status_version: 1,
      space_id: spaceId, access_generation: '1', revision: '1', offset: 0,
      space: { title: 'Untrusted', preferred_view: 'board' }, zones: [],
      items: [{ item_id: 'f1', author_device_id: owner.deviceId, title: 'F', kind: 'file', file_size_bytes: 1, item_revision: '1', access_generation: '1' }],
    }),
  });
  await tick();
  dc.onmessage({ data: toBuf({ type: FILE_STATUS_TYPES.SESSION, file_status_version: 1, space_id: spaceId, access_generation: '1', check_session_id: 'fchk-t' }) });
  dc.onmessage({
    data: toBuf({
      type: FILE_STATUS_TYPES.SNAPSHOT, file_status_version: 1, space_id: spaceId, access_generation: '1',
      snapshot_id: '1', status_seq: '1', page_index: 0, total_pages: 1,
      entries: [{ item_id: 'f1', content_version: 'v1', effective_availability: 'owner_offline', verification_state: 'pending', reason: 'verification_pending' }],
    }),
  });
  await new Promise(r => setTimeout(r, 25));
  assert.equal(fpCalls, 0);
  assert.equal(verifyCalls, 0);
});

test('fingerprint read error fails closed (never compares null === null) and organizer mismatch rejects admission', async t => {
  const spaceId = 'space-fail-closed-fp';
  const owner = makeP256Identity('33333333-2222-4333-8444-555555555555');
  const org = makeP256Identity('cccccccc-bbbb-4ccc-8ddd-eeeeeeeeeeee');
  const rogue = makeP256Identity('dddddddd-bbbb-4ccc-8ddd-eeeeeeeeeeee');

  // Case 1: fingerprint error -> zero REPORTs emitted
  const fakeFpErr = makeFakeNativeGuestAdapter({
    identity: owner,
    trust: { organizerDeviceId: org.deviceId, organizerPublicKeyB64: org.publicKeyB64 },
    fingerprintError: true,
  });
  const bus1 = new EventEmitter();
  const out1 = on(bus1, 'out');
  const next1 = async () => (await out1.next()).value[0];
  const sock1: any = { send: (raw: string) => bus1.emit('out', JSON.parse(raw)), close() {} };
  const sent1: Uint8Array[] = [];
  const peer1: any = {
    sctp: { maxMessageSize: 8192 },
    async setRemoteDescription() {}, async addIceCandidate() {},
    async createAnswer() { return { type: 'answer', sdp: 'v=0' }; }, async setLocalDescription(d: any) { this.localDescription = d; }, close() {},
  };
  const guest1 = connectSpaceGuest(
    { type: 'resume', origin: 'https://dd.denbych.com', spaceId },
    'OwnerWin', '', () => {}, () => peer1, () => sock1,
    { nativeGuest: fakeFpErr.adapter, identityMode: 'resume' },
  );
  t.after(guest1.close);
  sock1.onmessage({ data: JSON.stringify({ type: 'CHALLENGE', nonce: '1'.repeat(64) }) });
  const j1 = await next1();
  assert.equal(j1.membership, 'resume');
  assert.equal(j1.inviteId, 'resume');
  assert.equal('proof' in j1, false);
  sock1.onmessage({ data: JSON.stringify({ type: 'SPACE_JOIN_PENDING', peerId: owner.deviceId, iceServers: [] }) });
  sock1.onmessage({ data: JSON.stringify({ type: 'SPACE_ADMITTED', peerId: owner.deviceId, role: 'member', organizerDeviceId: org.deviceId, organizerPublicKeyB64: org.publicKeyB64 }) });
  sock1.onmessage({ data: JSON.stringify({ type: 'SPACE_OFFER', fromPeerId: org.deviceId, sdp: 'v=0' }) });
  await next1();
  const dc1: any = { label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null, readyState: 'open', close() {}, send(d: Uint8Array) { sent1.push(d); } };
  peer1.ondatachannel({ channel: dc1 });
  dc1.onmessage({ data: toBuf({ type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, file_status_version: 1, space_id: spaceId, access_generation: '1', revision: '1', offset: 0, space: { title: 'FP', preferred_view: 'board' }, zones: [], items: [{ item_id: 'f1', author_device_id: owner.deviceId, title: 'F', kind: 'file', file_size_bytes: 1, item_revision: '1', access_generation: '1' }] }) });
  await tick();
  dc1.onmessage({ data: toBuf({ type: FILE_STATUS_TYPES.SESSION, file_status_version: 1, space_id: spaceId, access_generation: '1', check_session_id: 'fchk-e' }) });
  dc1.onmessage({ data: toBuf({ type: FILE_STATUS_TYPES.SNAPSHOT, file_status_version: 1, space_id: spaceId, access_generation: '1', snapshot_id: '1', status_seq: '1', page_index: 0, total_pages: 1, entries: [{ item_id: 'f1', content_version: 'v1', effective_availability: 'owner_offline', verification_state: 'pending', reason: 'verification_pending' }] }) });
  await new Promise(r => setTimeout(r, 30));
  assert.equal(sent1.map(d => decodeReportFrame(d, 8192)).filter(Boolean).length, 0);

  // Case 2: organizer key mismatch on resume -> INVALID_ADMISSION
  const fakeOrgMismatch = makeFakeNativeGuestAdapter({
    identity: owner,
    trust: { organizerDeviceId: org.deviceId, organizerPublicKeyB64: org.publicKeyB64 },
  });
  const events2: GuestChannelEvent[] = [];
  const bus2 = new EventEmitter();
  const out2 = on(bus2, 'out');
  const sock2: any = { send: (raw: string) => bus2.emit('out', JSON.parse(raw)), close() {} };
  const guest2 = connectSpaceGuest(
    { type: 'resume', origin: 'https://dd.denbych.com', spaceId },
    'OwnerWin', '', e => events2.push(e), () => peer1, () => sock2,
    { nativeGuest: fakeOrgMismatch.adapter, identityMode: 'resume' },
  );
  t.after(guest2.close);
  sock2.onmessage({ data: JSON.stringify({ type: 'CHALLENGE', nonce: '2'.repeat(64) }) });
  await out2.next();
  sock2.onmessage({ data: JSON.stringify({ type: 'SPACE_JOIN_PENDING', peerId: owner.deviceId, iceServers: [] }) });
  sock2.onmessage({ data: JSON.stringify({ type: 'SPACE_ADMITTED', peerId: owner.deviceId, role: 'member', organizerDeviceId: org.deviceId, organizerPublicKeyB64: rogue.publicKeyB64 }) });
  await new Promise(r => setTimeout(r, 20));
  assert.deepEqual(events2.at(-1), { type: 'ended', code: 'INVALID_ADMISSION' });
});

test('trusted native route preserves move/zone/drag UInt64 signatures and SpaceGuestPanel wires Tauri adapter', async t => {
  const spaceId = 'space-native-sign-1';
  const owner = makeP256Identity('44444444-2222-4333-8444-555555555555');
  const org = makeP256Identity('eeeeeeee-bbbb-4ccc-8ddd-111111111111');
  const fake = makeFakeNativeGuestAdapter({
    identity: owner,
    trust: { organizerDeviceId: org.deviceId, organizerPublicKeyB64: org.publicKeyB64 },
  });
  const bus = new EventEmitter();
  const out = on(bus, 'out');
  const sock: any = { send: (raw: string) => bus.emit('out', JSON.parse(raw)), close() {} };
  const signal = joinSpaceGuest(
    { type: 'resume', origin: 'https://dd.denbych.com', spaceId },
    'OwnerWin', '', () => {}, () => sock,
    { nativeAuth: fake.adapter, identityMode: 'resume' },
  );
  t.after(signal.close);
  sock.onmessage({ data: JSON.stringify({ type: 'CHALLENGE', nonce: '3'.repeat(64) }) });
  await out.next();
  sock.onmessage({ data: JSON.stringify({ type: 'SPACE_JOIN_PENDING', peerId: owner.deviceId, iceServers: [] }) });
  sock.onmessage({ data: JSON.stringify({ type: 'SPACE_ADMITTED', peerId: owner.deviceId, role: 'member', organizerDeviceId: org.deviceId, organizerPublicKeyB64: org.publicKeyB64 }) });
  await new Promise(r => setTimeout(r, 20));

  const mv = await signal.signMove(
    { item_id: 'loose-1', item_revision: '9007199254740993', access_generation: '18446744073709551615', board_x: 1, board_y: 2, board_width: 100, board_height: 80, board_z_index: 2 },
    10, 20, '7',
  );
  const mvEnv = JSON.parse(new TextDecoder().decode(mv.frame));
  assert.equal(mvEnv.type, 'SPACE_MOVE');
  assert.equal(mvEnv.drag_token, '7');
  assert.match(mvEnv.operation, /"base_item_revision":9007199254740993,"access_generation":18446744073709551615}/);

  const zn = await signal.signZoneCommand(
    {
      catalog_version: 2, zone_commands_version: 1, cursor_version: 1, drag_version: 1, zone_drag_version: 1,
      space_id: spaceId, access_generation: '18446744073709551615',
      zones: [{ zone_id: 'z-1', title: 'Z', revision: '9007199254740995', board_x: 0, board_y: 0, board_width: 200, board_height: 150, board_z_index: 1 }],
      items: [],
    },
    { action: 'move_zone', zone_id: 'z-1', world_origin: { x: 50, y: -25 } },
    { dragToken: '9', expectedZoneRevision: '9007199254740995' },
  );
  const znEnv = JSON.parse(new TextDecoder().decode(zn.frame));
  assert.equal(znEnv.type, 'SPACE_ZONE_COMMAND');
  assert.equal(znEnv.drag_token, '9');
  assert.match(znEnv.operation, /"base_item_revision":9007199254740995,"access_generation":18446744073709551615}/);

  // Verify createTauriSpaceGuestAdapter maps to narrow Tauri commands (no generic sign command)
  const called: string[] = [];
  const tauriAdapter = createTauriSpaceGuestAdapter(async <T>(cmd: string): Promise<T> => {
    called.push(cmd);
    return undefined as T;
  });
  await tauriAdapter.beginSession({ spaceId, origin: 'https://dd.denbych.com', mode: 'auto' });
  await tauriAdapter.signJoin({ guestSessionId: 'gs', spaceId, inviteId: 'resume', nonce: '0'.repeat(64) });
  await tauriAdapter.endSession({ guestSessionId: 'gs', reason: 'CANCELLED' });
  assert.deepEqual(called, ['spaces_guest_session_begin', 'spaces_guest_sign_join', 'spaces_guest_session_end']);

  // Verify SpaceGuestPanel connects createTauriSpaceGuestAdapter when running inside Tauri DEV
  const panelSrc = readFileSync(new URL('../src/components/SpaceGuestPanel.tsx', import.meta.url), 'utf8');
  assert.match(panelSrc, /createTauriSpaceGuestAdapter\(invoke\)/);
  assert.match(panelSrc, /identityMode:\s*'auto'/);
  assert.match(panelSrc, /__TAURI_INTERNALS__/);
});

for (const transferBytes of [false, true]) test(transferBytes
  ? 'Windows direct owner serves authenticated blocks only on the dedicated channel'
  : 'trusted direct owner and requester authenticate, renew once, reject stale IPC and never expose key bytes', { timeout: 8000 }, async t => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1_800_000_000_000 });
  const org = makeP256Identity('org'), source = makeP256Identity('source'), recipient = makeP256Identity('recipient');
  const payload = randomBytes(12410);
  const spaceId = 'space-owner-direct', generation = '9007199254741001', item = 'file-42';
  const v = { transfer_control_version: 1 };
  const peers = new Map<string, any>(), direct = new Map<string, any>(), ipc: any[] = [];
  const waitFor = async (condition: () => boolean) => {
    for (let i = 0; i < 500 && !condition(); ++i) await tick();
    assert.ok(condition(), JSON.stringify([...peers.values()].map(p => p.sent.map(f => f.type))));
  };
  let release!: () => void;
  const pending = new Promise<void>(resolve => { release = resolve; });
  function makePeer(id: string) {
    const pc: any = {
      async createOffer() { return { type: 'offer', sdp: 'v=0\r\na=fingerprint:offer' }; },
      async createAnswer() { return { type: 'answer', sdp: 'v=0\r\na=fingerprint:answer' }; },
      async setLocalDescription() {},
      createDataChannel(label) {
        this.dc = { label, ordered: true, bufferedAmount: 0, readyState: 'connecting', close() { this.readyState = 'closed'; } };
        return this.dc;
      },
      async setRemoteDescription(desc) {
        if (desc.type !== 'answer') return;
        const other = direct.get(source.deviceId);
        const a = this.dc, b = other.createDataChannel(a.label);
        other.ondatachannel({ channel: b });
        a.send = data => setImmediate(() => b.onmessage({ data: new Uint8Array(data).buffer }));
        b.send = data => setImmediate(() => a.onmessage({ data: new Uint8Array(data).buffer }));
        a.readyState = b.readyState = 'open';
        a.onopen(); b.onopen();
      },
      close() { this.closed = true; },
    };
    direct.set(id, pc);
    return pc;
  }

  for (const identity of [source, recipient]) {
    const { deviceId } = identity;
    const fake = makeFakeNativeGuestAdapter({ identity });
    const tauri = createTauriSpaceGuestAdapter(async (command, args: any) => {
      ipc.push({ deviceId, command, ...args });
      if (command === 'spaces_direct_read_chunk') {
        assert.equal(args.peerDeviceId, 'recipient');
        assert.equal(deviceId, 'source');
        if (args.offset === payload.length) return {sha256: createHash('sha256').update(payload).digest('hex')};
        return {data: payload.subarray(args.offset, args.offset + 12288).toString('base64')};
      }
      if (command === 'spaces_direct_redeem') {
        if (args.grant.grant_id === 'g2') await pending;
        return;
      }
      assert.equal(command, 'spaces_direct_sign');
      return identity.sign(JSON.stringify(['dd-space-direct-v1', args.grant.signature_b64, deviceId,
        args.kind, args.payload, args.mid ?? '']));
    });
    fake.adapter.signDirect = tauri.signDirect;
    fake.adapter.redeemDirect = tauri.redeemDirect;
    fake.adapter.readDirectChunk = tauri.readDirectChunk;
    const bus = new EventEmitter(), incoming = on(bus, 'join'), sent: any[] = [];
    const socket: any = { send: data => bus.emit('join', JSON.parse(data)), close() {} };
    const fromHost = msg => socket.onmessage({ data: JSON.stringify(msg) });
    const catalogPc: any = { close() {} };
    let first = true;
    const guest = connectSpaceGuest(`https://dd.denbych.com/space/${spaceId}?i=test#${randomBytes(32).toString('base64url')}`,
      deviceId, '0023', () => {}, () => first ? (first = false, catalogPc) : makePeer(deviceId),
      () => socket, { nativeGuest: fake.adapter, identityMode: 'enroll' });
    t.after(guest.close);
    fromHost({ type: 'CHALLENGE', nonce: 'a'.repeat(64) });
    await incoming.next();
    fromHost({ type: 'SPACE_JOIN_PENDING', peerId: deviceId, iceServers: [] });
    fromHost({ type: 'SPACE_ADMITTED', peerId: deviceId, role: 'member', organizerDeviceId: org.deviceId,
      organizerPublicKeyB64: org.publicKeyB64 });
    await waitFor(() => !!catalogPc.ondatachannel);
    const dc: any = {
      label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null, readyState: 'open',
      close() { this.readyState = 'closed'; },
      send(bytes) {
        const msg = JSON.parse(new TextDecoder().decode(bytes));
        sent.push(msg);
        if (msg.type === 'SPACE_TRANSFER_SIGNAL') {
          peers.get(deviceId === 'source' ? 'recipient' : 'source').publish(msg);
        }
      },
    };
    catalogPc.ondatachannel({ channel: dc });
    const publish = msg => dc.onmessage({ data: toBuf(msg) });
    peers.set(deviceId, { guest, publish, sent });
    const header = { file_status_version: 1, access_generation: generation, space_id: spaceId };
    publish({ ...header, ...v, type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, direct_link_version: 1,
      revision: '1', offset: 0, space: { title: 'Direct', preferred_view: 'list' }, zones: [],
      items: [{ item_id: item, kind: 'file', file_size_bytes: payload.length, author_device_id: 'source', title: 'A', item_revision: '1', access_generation: generation }] });
    assert.ok(!sent.some(m => m.type === 'SPACE_TRANSFER_SUBSCRIBE'));
    publish({ ...header, type: 'SPACE_FILE_STATUS_SESSION', check_session_id: 'fchk-10' });
    publish({ ...header, type: 'SPACE_FILE_STATUS_SNAPSHOT', snapshot_id: '1', status_seq: '1', page_index: 0, total_pages: 1,
      entries: [{ item_id: item, content_version: 'v1', effective_availability: 'available', verification_state: 'verified', reason: 'available' }] });
    await waitFor(() => sent.some(m => m.type === 'SPACE_TRANSFER_DIRECT_SUBSCRIBE'));
  }
  const a = peers.get('recipient'), b = peers.get('source');
  const transfer = a.guest.requestTransfer(item);
  assert.ok(transfer);
  function issue(id: string) {
    const raw = {
      grant_id: id, space_id: spaceId, access_generation: generation, organizer_device_id: org.deviceId,
      requester_device_id: 'recipient', owner_device_id: 'source', item_id: item, content_version: 'v1',
      transfer_id: transfer, issued_at_ms: String(Date.now()), expires_at_ms: String(Date.now() + 10000),
    };
    const grant = { ...raw, signature_b64: org.sign('DownDone-Space-Grant-v1\0' + Object.values(raw).join('|')) };
    for (const [p, remote] of [[b, recipient], [a, source]]) {
      p.publish({ ...v, type: 'SPACE_TRANSFER_GRANT', grant, peer_public_key_b64: remote.publicKeyB64 });
      p.publish({ ...v, type: 'SPACE_TRANSFER_CONNECT', transfer_id: transfer, grant_id: id, peer_device_id: remote.deviceId });
    }
  }
  issue('g1');
  await waitFor(() => a.guest.readyTransferIds()[0] === transfer && b.guest.readyTransferIds()[0] === transfer);
  if (transferBytes) {
    const id = await a.guest.downloadFile(item);
    assert.ok(id);
    assert.equal(await a.guest.downloadFile(item), id);
    await waitFor(() => a.guest.fileDownloads()[0].state === 'completed');
    assert.deepEqual(Buffer.from(await a.guest.downloadResult(id).arrayBuffer()), payload);
    assert.deepEqual(ipc.filter(m => m.command === 'spaces_direct_read_chunk').map(m => m.offset), [0, 12288, 12410]);
    assert.equal(a.sent.filter(f => f.type === 'SPACE_TRANSFER_REQUEST').length, 1);
    for (const f of [...a.sent, ...b.sent]) assert.ok(!JSON.stringify(f).includes(payload.subarray(0, 24).toString('base64')));
    return;
  }
  const old = [...direct.values()];
  assert.deepEqual(ipc.filter(m => m.command === 'spaces_direct_redeem').map(m => m.deviceId), ['source']);
  assert.ok(ipc.every(m => m.spaceId === spaceId && m.guestSessionId === 'gs-1' &&
    m.grant.access_generation === generation && !('bytes' in m)));
  assert.ok(ipc.some(m => m.kind === 'proof' && m.mid));
  t.mock.timers.tick(7999);
  assert.ok(!a.sent.some(f => f.type === 'SPACE_TRANSFER_RENEW'));
  t.mock.timers.tick(1);
  assert.deepEqual(a.sent.filter(f => f.type === 'SPACE_TRANSFER_RENEW'), [
    { ...v, type: 'SPACE_TRANSFER_RENEW', transfer_id: transfer, grant_id: 'g1' },
  ]);
  assert.ok(!b.sent.some(f => f.type === 'SPACE_TRANSFER_RENEW'));
  direct.get('source').dc.onclose();
  assert.deepEqual(b.guest.readyTransferIds(), []);
  issue('g2');
  await waitFor(() => ipc.some(m => m.command === 'spaces_direct_redeem' && m.grant.grant_id === 'g2'));
  assert.ok(old.every(pc => pc.closed));
  assert.equal(a.guest.requestTransfer(item), transfer);
  assert.equal(a.sent.filter(f => f.type === 'SPACE_TRANSFER_REQUEST').length, 1);
  assert.deepEqual(b.guest.readyTransferIds(), []);
  assert.equal(b.guest.cancelTransfer(transfer), true);
  release();
  await tick();
  assert.deepEqual(b.guest.readyTransferIds(), []);
  assert.deepEqual(b.guest.activeTransferGrants(), []);
  a.guest.close();
  assert.ok([...direct.values()].every(pc => pc.closed));
});
