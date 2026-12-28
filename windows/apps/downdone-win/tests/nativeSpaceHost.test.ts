import test from 'node:test';
import assert from 'node:assert/strict';
import {
  SPACE_CATALOG_CHANGED_EVENT,
  SPACE_MEMBER_REVOKED_EVENT,
  startNativeSpaceHostWithDeps,
} from '../src/p2p/nativeSpaceHost.ts';
import type { NativeSpaceHostDeps } from '../src/p2p/nativeSpaceHost.ts';
import { catalogReader } from '../src/p2p/spaceGuestChannel.ts';
import type { SpaceCatalog } from '../src/p2p/spaceGuestChannel.ts';
import type { SpaceHostEvent } from '../src/p2p/spaceHost.ts';

const tick = () => new Promise(resolve => setImmediate(resolve));
const decode = (bytes: Uint8Array | ArrayBuffer) =>
  JSON.parse(new TextDecoder().decode(bytes instanceof ArrayBuffer ? new Uint8Array(bytes) : bytes));
const encode = (msg: unknown) => new TextEncoder().encode(JSON.stringify(msg)).buffer;

type MockPeer = {
  peerId: string;
  dc: {
    readyState: string;
    bufferedAmount: number;
    binaryType: string;
    onopen: (() => void) | null;
    onclose: (() => void) | null;
    onerror: (() => void) | null;
    onmessage: ((event: { data: ArrayBuffer }) => unknown) | null;
    sent: Array<Record<string, unknown>>;
    send: (data: Uint8Array) => void;
    close: () => void;
  };
  pc: {
    sctp: { maxMessageSize: number };
    localDescription?: { type: string; sdp: string };
    remoteDescription?: { type: string; sdp: string };
    closed: boolean;
    createDataChannel: () => MockPeer['dc'];
    createOffer: () => Promise<{ type: string; sdp: string }>;
    setLocalDescription: (desc: { type: string; sdp: string }) => Promise<void>;
    setRemoteDescription: (desc: { type: string; sdp: string }) => Promise<void>;
    addIceCandidate: (candidate: RTCIceCandidateInit) => Promise<void>;
    close: () => void;
  };
};

type ListenerEntry = {
  event: string;
  handler: (event: { payload: unknown }) => void;
  unlisted: boolean;
};

function createHarness(options?: {
  spaceId?: string;
  isDev?: boolean;
  failListenOn?: string;
  failStartHost?: Error;
  iceServers?: Array<{ urls: string }>;
  onCatalogChanged?: (revision: string) => void;
  onHostChange?: (args: Record<string, unknown>) => string;
}) {
  const spaceId = options?.spaceId ?? 'space-1';
  const listeners: ListenerEntry[] = [];
  const peers: MockPeer[] = [];
  const revoked: string[] = [];
  const hostClosed = { count: 0 };
  const hostEvents: SpaceHostEvent[] = [];
  const panelCatalogRevisions: string[] = [];
  const catalogRequests: Array<Record<string, unknown>> = [];
  let catalogState: Omit<SpaceCatalog, 'zones'> = {
    revision: '1',
    space: { title: 'Test Board', preferred_view: 'board' },
    items: [],
  };
  let nextMoveStatus: 'applied' | 'conflict' | 'duplicate' | 'denied' = 'applied';
  let nextMoveRevision = '2';
  let nextZoneStatus: 'applied' | 'conflict' | 'duplicate' | 'denied' = 'applied';
  let nextZoneRevision = '2';
  const zoneRequests: Array<Record<string, unknown>> = [];
  let emitHostEvent: ((event: SpaceHostEvent) => void) | undefined;

  const onChange = options?.onHostChange;
  const deps: NativeSpaceHostDeps = {
    isDev: options?.isDev ?? true,
    listen: async (event, handler) => {
      if (options?.failListenOn === event) {
        throw new Error(`listen failed for ${event}`);
      }
      const entry: ListenerEntry = {
        event,
        handler: handler as (event: { payload: unknown }) => void,
        unlisted: false,
      };
      listeners.push(entry);
      return () => {
        entry.unlisted = true;
      };
    },
    invoke: async <T>(command: string, args?: Record<string, unknown>): Promise<T> => {
      if (command === 'spaces_host_catalog') {
        catalogRequests.push(args ?? {});
        return JSON.stringify({
          type: 'SPACE_CATALOG_SNAPSHOT',
          revision: catalogState.revision,
          offset: 0,
          space: catalogState.space,
          catalog_version: args?.catalogVersion,
          zone_commands_version: args?.catalogVersion === 2 ? 1 : undefined,
          space_id: args?.spaceId,
          access_generation: '1',
          zones: [],
          items: catalogState.items.map(item => ({
            author_device_id: 'organizer', ...item, item_revision: catalogState.revision, access_generation: '1',
          })),
        }) as T;
      }
      if (command === 'spaces_host_move') {
        return JSON.stringify({
          type: 'SPACE_MOVE_RESULT',
          id: 'op-guest-1',
          status: nextMoveStatus,
          ...(nextMoveStatus === 'applied' ? { revision: nextMoveRevision } : {}),
        }) as T;
      }
      if (command === 'spaces_host_zone') {
        zoneRequests.push(args ?? {});
        return JSON.stringify({
          type: 'SPACE_ZONE_RESULT',
          id: 'op-zone-1',
          status: nextZoneStatus,
          ...(nextZoneStatus === 'denied' ? {} : { revision: nextZoneRevision }),
        }) as T;
      }
      if (command === 'spaces_host_change') {
        if (onChange) return onChange(args ?? {}) as T;
        return JSON.stringify({
          type: 'SPACE_CATALOG_CHANGED',
          revision: String(BigInt(String(args?.baseRevision ?? '0')) + 1n),
        }) as T;
      }
      return undefined as T;
    },
    startHost: async (_id, _policy, notify) => {
      emitHostEvent = notify;
      if (options?.failStartHost) throw options.failStartHost;
      return {
        close() {
          hostClosed.count += 1;
          notify({ type: 'ended', code: 'CANCELLED' });
        },
        revoke(peerId: string) {
          revoked.push(peerId);
        },
        async decide() {},
        offer() {},
        sendIce() {},
      };
    },
    createPeer: () => {
      const dc: MockPeer['dc'] = {
        readyState: 'open',
        bufferedAmount: 0,
        binaryType: 'arraybuffer',
        onopen: null,
        onclose: null,
        onerror: null,
        onmessage: null,
        sent: [],
        send(bytes) {
          this.sent.push(decode(bytes));
        },
        close() {
          this.readyState = 'closed';
        },
      };
      const pc: MockPeer['pc'] = {
        sctp: { maxMessageSize: 16384 },
        closed: false,
        createDataChannel: () => dc,
        async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
        async setLocalDescription(desc) { this.localDescription = desc; },
        async setRemoteDescription(desc) { this.remoteDescription = desc; },
        async addIceCandidate() {},
        close() { this.closed = true; },
      };
      peers.push({ peerId: '', dc, pc });
      return pc as unknown as RTCPeerConnection;
    },
  };

  function emitTauri(event: string, payload: unknown) {
    for (const entry of listeners) {
      if (!entry.unlisted && entry.event === event) {
        entry.handler({ payload });
      }
    }
  }

  async function start() {
    const handle = await startNativeSpaceHostWithDeps(
      spaceId,
      event => hostEvents.push(event),
      {
        onCatalogChanged: rev => {
          panelCatalogRevisions.push(rev);
          options?.onCatalogChanged?.(rev);
        },
      },
      deps,
    );
    emitHostEvent?.({
      type: 'ready',
      inviteUrl: `https://dd.denbych.com/space/${spaceId}?i=inv1#${'A'.repeat(43)}`,
      pin: '0042',
      iceServers: options?.iceServers ?? [],
    });
    return handle;
  }

  async function connectGuest(peerId: string) {
    const before = peers.length;
    emitHostEvent?.({ type: 'admitted', peerId, role: 'member', publicKeyB64: `key-${peerId}` });
    emitHostEvent?.({ type: 'answer', peerId, sdp: 'v=0' });
    await tick();
    const peer = peers[before];
    peer.peerId = peerId;
    peer.dc.onopen?.();

    const snapshots: SpaceCatalog[] = [];
    let pending: Promise<void> = Promise.resolve();
    const reader = catalogReader(
      frame => {
        const delivery = peer.dc.onmessage?.({ data: frame.buffer });
        pending = Promise.resolve(delivery).then(() => {});
      },
      snapshot => snapshots.push(snapshot),
    );
    const flush = async () => {
      for (let i = 0; i < 6; i++) {
        await pending;
        await tick();
        const latestSent = peer.dc.sent.at(-1);
        if (latestSent && processed < peer.dc.sent.length) {
          while (processed < peer.dc.sent.length) {
            const msg = peer.dc.sent[processed++];
            if (msg.type === 'SPACE_ZONE_RESULT') continue;
            reader.read(encode(msg));
          }
        }
      }
    };
    let processed = 0;
    reader.refresh();
    await flush();
    return { peer, reader, snapshots, flush };
  }

  return {
    deps,
    listeners,
    peers,
    revoked,
    hostClosed,
    hostEvents,
    panelCatalogRevisions,
    catalogRequests,
    zoneRequests,
    emitTauri,
    emitHostEvent: (event: SpaceHostEvent) => emitHostEvent?.(event),
    start,
    connectGuest,
    setCatalog(next: Omit<SpaceCatalog, 'zones'>) { catalogState = next; },
    setNextMove(status: 'applied' | 'conflict' | 'duplicate' | 'denied', revision: string) {
      nextMoveStatus = status;
      nextMoveRevision = revision;
    },
    setNextZone(status: 'applied' | 'conflict' | 'duplicate' | 'denied', revision: string) {
      nextZoneStatus = status;
      nextZoneRevision = revision;
    },
  };
}

test('two connected guests receive local organizer edits via revision notice and refresh without reconnecting', async () => {
  const h = createHarness();
  const handle = await h.start();

  const guest1 = await h.connectGuest('guest-1');
  const guest2 = await h.connectGuest('guest-2');
  assert.equal(guest1.snapshots.length, 1);
  assert.equal(guest2.snapshots.length, 1);
  assert.equal(h.panelCatalogRevisions.length, 0);

  const edits: Array<{ rev: string; items: SpaceCatalog['items'] }> = [
    { rev: '2', items: [{ item_id: 'note-1', kind: 'note', title: 'Draft', note_text: 'v1' }] },
    { rev: '3', items: [{ item_id: 'note-1', kind: 'note', title: 'Draft', note_text: 'v2' }] },
    {
      rev: '4',
      items: [
        { item_id: 'note-1', kind: 'note', title: 'Draft', note_text: 'v2' },
        { item_id: 'link-1', kind: 'link', title: 'Docs', link_url: 'https://example.com' },
      ],
    },
    {
      rev: '5',
      items: [
        { item_id: 'note-1', kind: 'note', title: 'Draft', note_text: 'v2', board_x: 120, board_y: 80, board_width: 200, board_height: 120, board_z_index: 1 },
        { item_id: 'link-1', kind: 'link', title: 'Docs', link_url: 'https://example.com' },
      ],
    },
    {
      rev: '6',
      items: [
        { item_id: 'note-1', kind: 'note', title: 'Draft', note_text: 'v2', board_x: 120, board_y: 80, board_width: 200, board_height: 120, board_z_index: 1 },
        { item_id: 'link-1', kind: 'link', title: 'Docs', link_url: 'https://example.com' },
        { item_id: 'file-1', kind: 'file', title: 'photo.jpg', file_size_bytes: 1024 },
      ],
    },
    {
      rev: '7',
      items: [
        { item_id: 'note-1', kind: 'note', title: 'Draft', note_text: 'v2', board_x: 120, board_y: 80, board_width: 200, board_height: 120, board_z_index: 1 },
        { item_id: 'link-1', kind: 'link', title: 'Docs', link_url: 'https://example.com' },
      ],
    },
  ];

  for (const edit of edits) {
    const before1 = guest1.peer.dc.sent.length;
    const before2 = guest2.peer.dc.sent.length;
    h.setCatalog({ revision: edit.rev, space: { title: 'Test Board', preferred_view: 'board' }, items: edit.items });
    h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: edit.rev });
    await tick();
    await tick();

    // Host sends only the revision notification proactively (never a full snapshot)
    assert.deepEqual(guest1.peer.dc.sent[before1], { type: 'SPACE_CATALOG_CHANGED', revision: edit.rev });
    assert.deepEqual(guest2.peer.dc.sent[before2], { type: 'SPACE_CATALOG_CHANGED', revision: edit.rev });

    await guest1.flush();
    await guest2.flush();
    assert.equal(guest1.snapshots.at(-1)?.revision, edit.rev);
    assert.deepEqual(guest1.snapshots.at(-1)?.items, edit.items.map(item => ({ author_device_id: 'organizer', ...item, item_revision: edit.rev, access_generation: '1' })));
    assert.equal(guest2.snapshots.at(-1)?.revision, edit.rev);
    assert.deepEqual(guest2.snapshots.at(-1)?.items, edit.items.map(item => ({ author_device_id: 'organizer', ...item, item_revision: edit.rev, access_generation: '1' })));
    assert.equal(guest1.peer.pc.closed, false);
    assert.equal(guest2.peer.pc.closed, false);
  }

  // Local edits must not trigger organizer panel reload callback
  assert.deepEqual(h.panelCatalogRevisions, []);

  // Guest SPACE_MOVE still notifies both guests and triggers organizer panel reload once
  h.setCatalog({
    revision: '8',
    space: { title: 'Test Board', preferred_view: 'board' },
    items: [
      { item_id: 'note-1', kind: 'note', title: 'Draft', note_text: 'v2', board_x: 240, board_y: 160, board_width: 200, board_height: 120, board_z_index: 1 },
      { item_id: 'link-1', kind: 'link', title: 'Docs', link_url: 'https://example.com' },
    ],
  });
  h.setNextMove('applied', '8');
  const sentBeforeMove1 = guest1.peer.dc.sent.length;
  const sentBeforeMove2 = guest2.peer.dc.sent.length;
  await guest1.peer.dc.onmessage?.({
    data: encode({ type: 'SPACE_MOVE', operation: '{"op_id":"op-guest-1"}' }),
  });
  // A matching local event after guest move must NOT emit a duplicate notification
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: '8' });
  await guest1.flush();
  await guest2.flush();
  assert.deepEqual(h.panelCatalogRevisions, ['8']);
  assert.deepEqual(
    guest1.peer.dc.sent.slice(sentBeforeMove1).filter(m => m.type === 'SPACE_CATALOG_CHANGED'),
    [{ type: 'SPACE_CATALOG_CHANGED', revision: '8' }],
  );
  assert.deepEqual(
    guest2.peer.dc.sent.slice(sentBeforeMove2).filter(m => m.type === 'SPACE_CATALOG_CHANGED'),
    [{ type: 'SPACE_CATALOG_CHANGED', revision: '8' }],
  );
  assert.equal(guest2.snapshots.at(-1)?.revision, '8');

  handle.close();
});

test('revoked guest is disconnected and gets no further edits while remaining guest refreshes', async () => {
  const h = createHarness();
  const handle = await h.start();
  const g1 = await h.connectGuest('guest-1');
  const g2 = await h.connectGuest('guest-2');

  h.emitTauri(SPACE_MEMBER_REVOKED_EVENT, ['space-1', 'guest-1']);
  assert.equal(g1.peer.pc.closed, true);
  assert.equal(g1.peer.dc.readyState, 'closed');
  assert.deepEqual(h.revoked, ['guest-1']);
  const g1SentAfterRevoke = g1.peer.dc.sent.length;

  h.setCatalog({
    revision: '2',
    space: { title: 'Test Board', preferred_view: 'board' },
    items: [{ item_id: 'secret-note', kind: 'note', title: 'After revoke' }],
  });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: '2' });
  await g2.flush();

  assert.equal(g1.peer.dc.sent.length, g1SentAfterRevoke);
  assert.equal(g2.snapshots.at(-1)?.revision, '2');
  assert.deepEqual(g2.snapshots.at(-1)?.items, [{ author_device_id: 'organizer', item_revision: '2', access_generation: '1', item_id: 'secret-note', kind: 'note', title: 'After revoke' }]);

  handle.close();
});

test('filters cross-space, invalid, duplicate, and out-of-order events while comparing u64 revisions losslessly', async () => {
  const h = createHarness();
  const handle = await h.start();
  const g1 = await h.connectGuest('guest-1');
  const baselineSent = g1.peer.dc.sent.length;

  // Cross-space and malformed payloads are ignored without closing the channel
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'other-space', revision: '99' });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, null);
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, []);
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: 9007199254740994 });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: '02' });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: '-5' });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: '18446744073709551616' });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: '', revision: '5' });
  h.emitTauri(SPACE_MEMBER_REVOKED_EVENT, ['other-space', 'guest-1']);
  assert.equal(g1.peer.pc.closed, false);
  assert.equal(g1.peer.dc.sent.length, baselineSent);

  // Revisions above Number.MAX_SAFE_INTEGER: out-of-order and duplicate suppressed
  const revHigh = '9007199254740994';
  const revLow = '9007199254740993';
  const revMax = '18446744073709551615';
  h.setCatalog({ revision: revHigh, space: { title: 'Test Board', preferred_view: 'board' }, items: [{ item_id: 'hi', kind: 'note', title: 'Draft' }] });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: revHigh });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: revLow });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: revHigh });
  await g1.flush();
  assert.equal(g1.snapshots.at(-1)?.revision, revHigh);

  const noticesAfterHigh = g1.peer.dc.sent.slice(baselineSent).filter(m => m.type === 'SPACE_CATALOG_CHANGED');
  assert.deepEqual(noticesAfterHigh, [{ type: 'SPACE_CATALOG_CHANGED', revision: revHigh }]);

  h.setCatalog({ revision: revMax, space: { title: 'Test Board', preferred_view: 'board' }, items: [{ item_id: 'max', kind: 'note', title: 'Draft' }] });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: revMax });
  await g1.flush();
  assert.equal(g1.snapshots.at(-1)?.revision, revMax);

  const allNotices = g1.peer.dc.sent.slice(baselineSent).filter(m => m.type === 'SPACE_CATALOG_CHANGED');
  assert.deepEqual(allNotices, [
    { type: 'SPACE_CATALOG_CHANGED', revision: revHigh },
    { type: 'SPACE_CATALOG_CHANGED', revision: revMax },
  ]);

  handle.close();
});

test('failed local write emits no notification and guests do not issue sync requests', async () => {
  const h = createHarness();
  const handle = await h.start();
  const g1 = await h.connectGuest('guest-1');
  const requestsBefore = h.catalogRequests.length;
  const sentBefore = g1.peer.dc.sent.length;

  // Simulate a failed write in Rust: no space-catalog-changed event emitted
  await tick();
  assert.equal(g1.peer.dc.sent.length, sentBefore);
  assert.equal(h.catalogRequests.length, requestsBefore);

  handle.close();
});

test('stop and restart unregisters old listeners cleanly and subscribes fresh ones', async () => {
  const h = createHarness();
  const first = await h.start();
  assert.equal(h.listeners.length, 2);
  assert.ok(h.listeners.every(l => !l.unlisted));

  first.close();
  assert.ok(h.listeners.every(l => l.unlisted));
  assert.equal(h.hostClosed.count, 1);

  // Events while stopped do nothing
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: '2' });

  const second = await h.start();
  assert.equal(h.listeners.length, 4);
  assert.equal(h.listeners.filter(l => !l.unlisted).length, 2);
  const g1 = await h.connectGuest('guest-after-restart');
  h.setCatalog({
    revision: '3',
    space: { title: 'Test Board', preferred_view: 'board' },
    items: [{ item_id: 'after-restart', kind: 'note', title: 'Draft' }],
  });
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: '3' });
  await g1.flush();
  assert.equal(g1.snapshots.at(-1)?.revision, '3');

  second.close();
  assert.ok(h.listeners.every(l => l.unlisted));
});

test('DEV guard, partial startup failures, listener failures, and STUN-only validation clean up all subscriptions', async () => {
  // Non-DEV refuses without registering listeners
  const nonDev = createHarness({ isDev: false });
  await assert.rejects(() => nonDev.start(), /Shared spaces unavailable/);
  assert.equal(nonDev.listeners.length, 0);

  // First listen fails: 0 leaked listeners
  const failFirst = createHarness({ failListenOn: SPACE_MEMBER_REVOKED_EVENT });
  await assert.rejects(() => failFirst.start(), /listen failed/);
  assert.equal(failFirst.listeners.length, 0);

  // Second listen fails: first listener is unregistered
  const failSecond = createHarness({ failListenOn: SPACE_CATALOG_CHANGED_EVENT });
  await assert.rejects(() => failSecond.start(), /listen failed/);
  assert.equal(failSecond.listeners.length, 1);
  assert.equal(failSecond.listeners[0].unlisted, true);

  // startHost fails: both listeners are unregistered
  const failStart = createHarness({ failStartHost: new Error('signaling down') });
  await assert.rejects(() => failStart.start(), /signaling down/);
  assert.equal(failStart.listeners.length, 2);
  assert.ok(failStart.listeners.every(l => l.unlisted));

  // STUN-only preserved: TURN ICE server in ready throws
  const turn = createHarness({ iceServers: [{ urls: 'turn:relay.invalid:3478' }] });
  await assert.rejects(() => turn.start(), /STUN|turn|relay/i);
  assert.equal(turn.listeners.length, 2);
});

test('native policy delegates registration and proof to Rust without passing hostToken from JS', async () => {
  const calls: Array<{ command: string; args?: Record<string, unknown> }> = [];
  let capturedPolicy: Parameters<NonNullable<NativeSpaceHostDeps['startHost']>>[1] | undefined;

  await startNativeSpaceHostWithDeps(
    'space-native-1',
    () => {},
    undefined,
    {
      isDev: true,
      listen: async () => () => {},
      invoke: async <T>(command: string, args?: Record<string, unknown>): Promise<T> => {
        calls.push({ command, args });
        if (command === 'spaces_host_register') {
          return { outcome: 'created', credentialState: 'available' } as T;
        }
        if (command === 'spaces_host_proof') {
          return 'a'.repeat(64) as T;
        }
        return undefined as T;
      },
      startHost: async (_id, policy) => {
        capturedPolicy = policy;
        return {
          close() {},
          revoke() {},
          async decide() {},
          offer() {},
          sendIce() {},
        };
      },
    },
  );

  assert.ok(capturedPolicy?.register);
  const reg = await capturedPolicy.register('space-native-1');
  assert.deepEqual(reg, { outcome: 'created', credentialState: 'available' });
  const proof = await capturedPolicy.proof('space-native-1', '0'.repeat(64), 'should-be-dropped');
  assert.equal(proof, 'a'.repeat(64));
  assert.equal(calls.length, 3);
  assert.equal(calls[0].command, 'spaces_host_session_active');
  assert.equal(calls[0].args?.spaceId, 'space-native-1');
  assert.equal(calls[0].args?.active, true);
  assert.equal(typeof calls[0].args?.sessionId, 'string');
  assert.deepEqual(calls.slice(1), [
    { command: 'spaces_host_register', args: { spaceId: 'space-native-1' } },
    { command: 'spaces_host_proof', args: { spaceId: 'space-native-1', nonce: '0'.repeat(64) } },
  ]);
});

test('spaces_host_zone forwards raw operation, notifies two guests once, and avoids duplicate Tauri echo', async () => {
  const h = createHarness();
  const handle = await h.start();
  const g1 = await h.connectGuest('guest-1');
  const g2 = await h.connectGuest('guest-2');

  const rawOp = '{"op_id":"op-zone-1","base_item_revision":9007199254740993}';
  h.setCatalog({
    revision: '2',
    space: { title: 'Test Board', preferred_view: 'board' },
    items: [{ item_id: 'note-1', kind: 'note', title: 'Updated' }],
  });
  h.setNextZone('applied', '2');
  const before1 = g1.peer.dc.sent.length;
  const before2 = g2.peer.dc.sent.length;
  await g1.peer.dc.onmessage?.({ data: encode({ type: 'SPACE_ZONE_COMMAND', operation: rawOp }) });
  await tick();
  await tick();
  h.emitTauri(SPACE_CATALOG_CHANGED_EVENT, { spaceId: 'space-1', revision: '2' });
  await g1.flush();
  await g2.flush();

  assert.deepEqual(h.zoneRequests, [{
    spaceId: 'space-1',
    peerId: 'guest-1',
    peerKey: 'key-guest-1',
    operationJson: rawOp,
  }]);
  assert.deepEqual(g1.peer.dc.sent.slice(before1, before1 + 2), [
    { type: 'SPACE_ZONE_RESULT', id: 'op-zone-1', status: 'applied', revision: '2' },
    { type: 'SPACE_CATALOG_CHANGED', revision: '2' },
  ]);
  assert.deepEqual(g2.peer.dc.sent.slice(before2, before2 + 1), [
    { type: 'SPACE_CATALOG_CHANGED', revision: '2' },
  ]);
  assert.deepEqual(h.panelCatalogRevisions, ['2']);
  assert.equal(g1.snapshots.at(-1)?.revision, '2');
  assert.equal(g2.snapshots.at(-1)?.revision, '2');

  handle.close();
});

test('spaces_host_change returning zone_delta v1 updates both guests with 0 spaces_host_catalog calls', async () => {
  let changeCalls = 0;
  const h = createHarness({
    onHostChange: args => {
      changeCalls += 1;
      return JSON.stringify({
        type: 'SPACE_CATALOG_CHANGED',
        base: String(args.baseRevision),
        revision: '2',
        zone_delta: {
          version: 1,
          kind: 'move_zone',
          access_generation: String(args.baseGeneration),
          zone_id: 'z-1',
          base_zone_revision: '1',
          zone_revision: '2',
          board_x: 55.25,
          board_y: -12.5,
          items: [],
        },
      });
    },
  });
  const handle = await h.start();
  const baseCatalog = {
    type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, zone_commands_version: 1,
    space_id: 'space-1', revision: '1', access_generation: '1', offset: 0,
    space: { title: 'Test Board', preferred_view: 'board' },
    zones: [{ zone_id: 'z-1', title: 'Zone 1', revision: '1', board_x: 0, board_y: 0, board_width: 300, board_height: 200, board_z_index: 1 }],
    items: [],
  };
  const origInvoke = h.deps.invoke;
  h.deps.invoke = async <T>(command: string, args?: Record<string, unknown>): Promise<T> => {
    if (command === 'spaces_host_catalog') {
      h.catalogRequests.push(args ?? {});
      return JSON.stringify(baseCatalog) as T;
    }
    return origInvoke<T>(command, args);
  };
  const g1 = await h.connectGuest('guest-1');
  const g2 = await h.connectGuest('guest-2');
  const catalogCallsBefore = h.catalogRequests.length;
  h.setNextZone('applied', '2');
  await g1.peer.dc.onmessage?.({ data: encode({ type: 'SPACE_ZONE_COMMAND', operation: '{"op_id":"op-z-delta"}' }) });
  await tick();
  await tick();
  await g1.flush();
  await g2.flush();
  assert.equal(changeCalls, 2);
  assert.equal(h.catalogRequests.length, catalogCallsBefore, 'no spaces_host_catalog reload after zone_delta');
  assert.equal(g1.snapshots.at(-1)?.revision, '2');
  assert.equal(g2.snapshots.at(-1)?.revision, '2');
  assert.equal(g1.snapshots.at(-1)?.zones[0]?.board_x, 55.25);
  assert.equal(g2.snapshots.at(-1)?.zones[0]?.board_y, -12.5);
  handle.close();
});

test('startNativeSpaceHostWithDeps wires spaces_host_drag_target and releases drag on revoke', async () => {
  const dragCalls: Array<Record<string, unknown>> = [];
  const hPeers: MockPeer[] = [];
  const listeners: ListenerEntry[] = [];
  let emitHostEvent: ((event: SpaceHostEvent) => void) | undefined;
  const deps: NativeSpaceHostDeps = {
    isDev: true,
    listen: async (event, handler) => {
      const entry: ListenerEntry = { event, handler: handler as (e: { payload: unknown }) => void, unlisted: false };
      listeners.push(entry);
      return () => { entry.unlisted = true; };
    },
    invoke: async <T>(command: string, args?: Record<string, unknown>): Promise<T> => {
      if (command === 'spaces_host_catalog') {
        return JSON.stringify({
          type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2,
          zone_commands_version: 1, cursor_version: 1, drag_version: 1,
          space_id: 'space-drag', revision: '5', access_generation: '1',
          space: { title: 'Board', preferred_view: 'board' }, offset: 0,
          zones: [], items: [],
        }) as T;
      }
      if (command === 'spaces_host_drag_target') {
        dragCalls.push(args ?? {});
        return { allowed: true, generation: '1', expiresAtMs: null, version: String(args?.revision ?? '1') } as T;
      }
      if (command === 'spaces_host_cursor_participants') {
        return { ownerId: 'org', ownerName: 'Org', name: 'Guest', role: 'member', generation: '1', expiresAtMs: null } as T;
      }
      if (command === 'spaces_host_move') {
        return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: 'op-1', status: 'denied' }) as T;
      }
      return undefined as T;
    },
    startHost: async (_id, _policy, notify) => {
      emitHostEvent = notify;
      return { close() {}, revoke() {}, async decide() {}, offer() {}, sendIce() {} };
    },
    createPeer: () => {
      const dc: MockPeer['dc'] = {
        readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
        onopen: null, onclose: null, onerror: null, onmessage: null,
        sent: [], send(bytes) { this.sent.push(decode(bytes)); },
        close() { this.readyState = 'closed'; },
      };
      const pc: MockPeer['pc'] = {
        sctp: { maxMessageSize: 16384 }, closed: false,
        createDataChannel: () => dc,
        async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
        async setLocalDescription(d) { this.localDescription = d; },
        async setRemoteDescription() {}, async addIceCandidate() {}, close() { this.closed = true; },
      };
      hPeers.push({ peerId: '', dc, pc });
      return pc as unknown as RTCPeerConnection;
    },
  };
  const handle = await startNativeSpaceHostWithDeps('space-drag', () => {}, undefined, deps);
  try {
    emitHostEvent?.({
      type: 'ready',
      inviteUrl: `https://dd.denbych.com/space/space-drag?i=i1#${'A'.repeat(43)}`,
      pin: '0042',
      iceServers: [],
    });
    for (const id of ['p1', 'p2']) {
      emitHostEvent?.({ type: 'admitted', peerId: id, role: 'member', publicKeyB64: `k-${id}` });
      emitHostEvent?.({ type: 'answer', peerId: id, sdp: 'v=0' });
    }
    await tick();
    for (const p of hPeers) {
      p.dc.onopen?.();
      await p.dc.onmessage?.({ data: encode({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
      await p.dc.onmessage?.({ data: encode({ type: 'SPACE_DRAG_SUBSCRIBE' }) });
    }
    await hPeers[0].dc.onmessage?.({ data: encode({ type: 'SPACE_DRAG_BEGIN', item_id: 'loose-1', revision: '5' }) });
    assert.equal(dragCalls.length, 1);
    assert.equal(dragCalls[0].peerId, 'p1');
    assert.equal(hPeers[1].dc.sent.at(-1).type, 'SPACE_DRAG_EVENT');
    assert.equal(hPeers[1].dc.sent.at(-1).status, 'granted');

    // Revoke p1 -> p2 immediately receives released.
    for (const entry of listeners) {
      if (!entry.unlisted && entry.event === SPACE_MEMBER_REVOKED_EVENT) {
        entry.handler({ payload: ['space-drag', 'p1'] });
      }
    }
    assert.equal(hPeers[1].dc.sent.at(-1).status, 'released');
    assert.equal(hPeers[1].dc.sent.at(-1).peer_id, 'p1');
  } finally {
    handle.close();
  }
});

test('startNativeSpaceHostWithDeps wires zone drag target and operationTargets and releases on revoke', async () => {
  const dragTargetCalls: Array<Record<string, unknown>> = [];
  const opTargetCalls: Array<Record<string, unknown>> = [];
  const zoneCalls: Array<Record<string, unknown>> = [];
  const hPeers: MockPeer[] = [];
  const listeners: ListenerEntry[] = [];
  let emitHostEvent: ((event: SpaceHostEvent) => void) | undefined;
  const deps: NativeSpaceHostDeps = {
    isDev: true,
    listen: async (event, handler) => {
      const entry: ListenerEntry = { event, handler: handler as (e: { payload: unknown }) => void, unlisted: false };
      listeners.push(entry);
      return () => { entry.unlisted = true; };
    },
    invoke: async <T>(command: string, args?: Record<string, unknown>): Promise<T> => {
      if (command === 'spaces_host_catalog') {
        return JSON.stringify({
          type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2,
          zone_commands_version: 1, cursor_version: 1, drag_version: 1, zone_drag_version: 1,
          space_id: 'space-zdrag', revision: '5', access_generation: '1',
          space: { title: 'Board', preferred_view: 'board' }, offset: 0,
          zones: [{ zone_id: 'z-1', title: 'Zone', revision: '2', board_x: 0, board_y: 0, board_width: 200, board_height: 150, board_z_index: 1 }],
          items: [],
        }) as T;
      }
      if (command === 'spaces_host_drag_target') {
        dragTargetCalls.push(args ?? {});
        return {
          allowed: true, generation: '1', expiresAtMs: null,
          targetKind: args?.targetKind ?? 'card', targetId: args?.targetId ?? args?.itemId,
          zoneId: args?.zoneId ?? null, version: String(args?.revision ?? '2'),
        } as T;
      }
      if (command === 'spaces_host_drag_operation_targets') {
        opTargetCalls.push(args ?? {});
        return { generation: '1', expiresAtMs: null, targets: [{ kind: 'zone', id: 'z-1', parent: '' }] } as T;
      }
      if (command === 'spaces_host_cursor_participants') {
        return { ownerId: 'org', ownerName: 'Org', name: 'Guest', role: 'member', generation: '1', expiresAtMs: null } as T;
      }
      if (command === 'spaces_host_move') {
        return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: 'op-1', status: 'denied' }) as T;
      }
      if (command === 'spaces_host_zone') {
        zoneCalls.push(args ?? {});
        return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: 'op-z', status: 'denied' }) as T;
      }
      return undefined as T;
    },
    startHost: async (_id, _policy, notify) => {
      emitHostEvent = notify;
      return { close() {}, revoke() {}, async decide() {}, offer() {}, sendIce() {} };
    },
    createPeer: () => {
      const dc: MockPeer['dc'] = {
        readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
        onopen: null, onclose: null, onerror: null, onmessage: null,
        sent: [], send(bytes) { this.sent.push(decode(bytes)); },
        close() { this.readyState = 'closed'; },
      };
      const pc: MockPeer['pc'] = {
        sctp: { maxMessageSize: 16384 }, closed: false,
        createDataChannel: () => dc,
        async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
        async setLocalDescription(d) { this.localDescription = d; },
        async setRemoteDescription() {}, async addIceCandidate() {}, close() { this.closed = true; },
      };
      hPeers.push({ peerId: '', dc, pc });
      return pc as unknown as RTCPeerConnection;
    },
  };
  const handle = await startNativeSpaceHostWithDeps('space-zdrag', () => {}, undefined, deps);
  try {
    emitHostEvent?.({
      type: 'ready',
      inviteUrl: `https://dd.denbych.com/space/space-zdrag?i=i1#${'A'.repeat(43)}`,
      pin: '0042',
      iceServers: [],
    });
    for (const id of ['p1', 'p2']) {
      emitHostEvent?.({ type: 'admitted', peerId: id, role: 'member', publicKeyB64: `k-${id}` });
      emitHostEvent?.({ type: 'answer', peerId: id, sdp: 'v=0' });
    }
    await tick();
    for (const p of hPeers) {
      p.dc.onopen?.();
      await p.dc.onmessage?.({ data: encode({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
      assert.equal(p.dc.sent[0].zone_drag_version, 1);
      await p.dc.onmessage?.({ data: encode({ type: 'SPACE_DRAG_SUBSCRIBE', zone_drag_version: 1 }) });
    }
    await hPeers[0].dc.onmessage?.({ data: encode({ type: 'SPACE_DRAG_BEGIN', target_kind: 'zone', target_id: 'z-1', revision: '2' }) });
    assert.equal(dragTargetCalls.length, 1);
    assert.equal(dragTargetCalls[0].targetKind, 'zone');
    assert.equal(hPeers[1].dc.sent.at(-1).status, 'granted');
    assert.equal(hPeers[1].dc.sent.at(-1).target_kind, 'zone');

    // Untokenized dissolve_zone on dragged zone is blocked via spaces_host_drag_operation_targets before spaces_host_zone.
    await hPeers[1].dc.onmessage?.({
      data: encode({
        type: 'SPACE_ZONE_COMMAND',
        operation: JSON.stringify({ op_id: 'op-dis', action: 'dissolve_zone', payload_json: '{"zone_id":"z-1","base_zone_revision":2}' }),
      }),
    });
    assert.equal(opTargetCalls.length, 1);
    assert.equal(zoneCalls.length, 0);
    assert.equal(hPeers[1].dc.sent.at(-1).type, 'SPACE_ZONE_RESULT');
    assert.equal(hPeers[1].dc.sent.at(-1).status, 'denied');

    // Revoke p1 -> p2 immediately receives zone released.
    for (const entry of listeners) {
      if (!entry.unlisted && entry.event === SPACE_MEMBER_REVOKED_EVENT) {
        entry.handler({ payload: ['space-zdrag', 'p1'] });
      }
    }
    assert.equal(hPeers[1].dc.sent.at(-1).status, 'released');
    assert.equal(hPeers[1].dc.sent.at(-1).target_kind, 'zone');
    assert.equal(hPeers[1].dc.sent.at(-1).target_id, 'z-1');
  } finally {
    handle.close();
  }
});

test('startNativeSpaceHostWithDeps wires organizer drag, session active guard, and reopen token floor', async () => {
  const sessionCalls: Array<{ sessionId: string; active: boolean }> = [];
  const orgTargetCalls: Array<Record<string, unknown>> = [];
  const orgCommitCalls: Array<Record<string, unknown>> = [];
  const localDrags: Array<Record<string, unknown>> = [];
  const spaceId = 'space-org-native';
  let emitHostEvent: ((event: SpaceHostEvent) => void) | undefined;
  let zoneRev = '2';

  const deps: NativeSpaceHostDeps = {
    isDev: true,
    listen: async () => () => {},
    invoke: async <T>(command: string, args?: Record<string, unknown>): Promise<T> => {
      if (command === 'spaces_host_session_active') {
        sessionCalls.push({ sessionId: String(args?.sessionId), active: Boolean(args?.active) });
        return undefined as T;
      }
      if (command === 'spaces_host_organizer_drag_target') {
        orgTargetCalls.push(args ?? {});
        const ok = args?.targetKind === 'zone' && args?.targetId === 'z-1' && args?.revision === zoneRev;
        return {
          allowed: ok, organizerDeviceId: 'org-1', generation: '1', expiresAtMs: null,
          targetKind: args?.targetKind, targetId: args?.targetId, zoneId: args?.zoneId ?? null,
          version: ok ? zoneRev : '',
        } as T;
      }
      if (command === 'spaces_host_organizer_drag_commit') {
        orgCommitCalls.push(args ?? {});
        if (args?.expectedVersion !== zoneRev) return JSON.stringify({ status: 'conflict', revision: '6' }) as T;
        zoneRev = String(BigInt(zoneRev) + 1n);
        return JSON.stringify({ status: 'applied', revision: '6' }) as T;
      }
      return undefined as T;
    },
    startHost: async (_id, _policy, notify) => {
      emitHostEvent = notify;
      return { close() {}, revoke() {}, async decide() {}, offer() {}, sendIce() {} };
    },
  };

  const h1 = await startNativeSpaceHostWithDeps(
    spaceId, () => {}, { onDrag: ev => localDrags.push({ ...ev }) }, deps,
  );
  emitHostEvent?.({
    type: 'ready',
    inviteUrl: `https://dd.denbych.com/space/${spaceId}?i=i1#${'A'.repeat(43)}`,
    pin: '0042',
    iceServers: [],
  });
  assert.equal(sessionCalls.length, 1);
  assert.equal(sessionCalls[0].active, true);

  const t1 = await h1.beginOrganizerDrag({ targetKind: 'zone', targetId: 'z-1', revision: '2' });
  assert.ok(t1);
  assert.equal(h1.previewOrganizerDrag(t1!, 10, 20), true);
  assert.equal(orgTargetCalls.length, 1);
  assert.equal(orgCommitCalls.length, 0);
  const fin1 = await h1.finishOrganizerDrag({
    token: t1!, targetKind: 'zone', targetId: 'z-1', revision: '2', x: 50, y: 60,
  });
  assert.equal(fin1.status, 'applied');
  assert.equal(orgCommitCalls.length, 1);
  assert.deepEqual(localDrags.map(e => e.status), ['granted', 'preview', 'released']);
  h1.close();
  assert.equal(sessionCalls.length, 2);
  assert.equal(sessionCalls[1].active, false);
  assert.equal(sessionCalls[1].sessionId, sessionCalls[0].sessionId);

  // Reopen issues strictly higher token and rejects old token from h1.
  const h2 = await startNativeSpaceHostWithDeps(spaceId, () => {}, undefined, deps);
  const t2 = await h2.beginOrganizerDrag({ targetKind: 'zone', targetId: 'z-1', revision: zoneRev });
  assert.ok(t2 && BigInt(t2) > BigInt(t1!));
  const oldFin = await h2.finishOrganizerDrag({
    token: t1!, targetKind: 'zone', targetId: 'z-1', revision: zoneRev, x: 1, y: 2,
  });
  assert.equal(oldFin.status, 'denied');
  assert.equal(h2.cancelOrganizerDrag(t2!), true);
  h2.close();
  assert.equal(sessionCalls.length, 4);
  assert.equal(sessionCalls[2].active, true);
  assert.equal(sessionCalls[3].active, false);
  assert.notEqual(sessionCalls[2].sessionId, sessionCalls[0].sessionId);
});
