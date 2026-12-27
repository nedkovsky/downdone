import test from 'node:test';
import assert from 'node:assert/strict';
import {
  copyHostText,
  isSpaceActionBlockedWhileHosting,
  sanitizeStartError,
  SpaceHostController,
} from '../src/p2p/spaceHostController.ts';
import type { SpaceHostEvent } from '../src/p2p/spaceHost.ts';
import type {
  SpaceHostHandle,
  SpaceHostSessionState,
  SpaceHostStarter,
} from '../src/p2p/spaceHostController.ts';

function createFakeStarter() {
  const calls: Array<{
    spaceId: string;
    notify: (event: SpaceHostEvent) => void;
    onCatalogChanged?: (revision: string) => void;
    deferred: ReturnType<typeof Promise.withResolvers<SpaceHostHandle>>;
    handle: {
      closedCount: number;
      decisions: Array<[string, boolean]>;
      close(): void;
      decide(requestId: string, approve: boolean): Promise<void>;
    };
  }> = [];

  const starter: SpaceHostStarter = (spaceId, notify, options) => {
    const deferred = Promise.withResolvers<SpaceHostHandle>();
    const handle = {
      closedCount: 0,
      decisions: [] as Array<[string, boolean]>,
      close() {
        this.closedCount += 1;
      },
      async decide(requestId: string, approve: boolean) {
        this.decisions.push([requestId, approve]);
      },
    };
    calls.push({
      spaceId,
      notify,
      onCatalogChanged: options?.onCatalogChanged,
      deferred,
      handle,
    });
    return deferred.promise;
  };

  return { starter, calls };
}

function createHarness(isDev = true) {
  const fake = createFakeStarter();
  const states: SpaceHostSessionState[] = [];
  const memberRefreshes: string[] = [];
  const catalogRefreshes: Array<[string, string]> = [];
  const controller = new SpaceHostController(fake.starter, {
    isDev,
    onChange: state => states.push(state),
    onMembersChanged: spaceId => memberRefreshes.push(spaceId),
    onCatalogChanged: (spaceId, rev) => catalogRefreshes.push([spaceId, rev]),
  });
  return { controller, states, memberRefreshes, catalogRefreshes, calls: fake.calls };
}

const VALID_URL = 'https://dd.denbych.com/space/space-1?i=inv1#' + 'A'.repeat(43);

test('automatic join flow preserves leading-zero PIN, exposes secrets only in ready, and updates members', async () => {
  const { controller, states, memberRefreshes, calls } = createHarness();
  const startPromise = controller.start('space-1');
  assert.equal(controller.getState().phase, 'starting');
  assert.equal(controller.getState().inviteUrl, null);
  assert.equal(controller.getState().pin, null);
  assert.equal(isSpaceActionBlockedWhileHosting(controller.getState().phase), true);

  const run = calls[0];
  run.deferred.resolve(run.handle);
  assert.equal(await startPromise, true);

  run.notify({ type: 'ready', inviteUrl: VALID_URL, pin: '0042', iceServers: [] });
  assert.equal(controller.getState().phase, 'ready');
  assert.equal(controller.getState().inviteUrl, VALID_URL);
  assert.equal(controller.getState().pin, '0042');
  assert.equal(isSpaceActionBlockedWhileHosting(controller.getState().phase), true);

  // answer / ice never enter state
  const stateCountBeforeSignal = states.length;
  run.notify({ type: 'answer', peerId: 'peer-1', sdp: 'v=0 secret-sdp' });
  run.notify({ type: 'ice', peerId: 'peer-1', candidate: { candidate: 'candidate:1 typ host' } });
  assert.equal(states.length, stateCountBeforeSignal);

  run.notify({ type: 'admitted', peerId: 'peer-1', role: 'member', publicKeyB64: 'pub-1' });
  assert.deepEqual(controller.getState().connectedPeers, [{ peerId: 'peer-1', role: 'member' }]);
  assert.deepEqual(memberRefreshes, ['space-1']);

  run.notify({ type: 'left', peerId: 'peer-1', requestId: 'req-1' });
  assert.deepEqual(controller.getState().connectedPeers, []);
  assert.deepEqual(memberRefreshes, ['space-1', 'space-1']);

  assert.equal(controller.stop(), true);
  assert.equal(run.handle.closedCount, 1);
  assert.equal(controller.getState().phase, 'stopped');
  assert.equal(controller.getState().inviteUrl, null);
  assert.equal(controller.getState().pin, null);
  assert.equal(isSpaceActionBlockedWhileHosting(controller.getState().phase), false);
});

test('manual pending requests: single decision, guest left before decision, and admitted never matches by name', async () => {
  const { controller, calls } = createHarness();
  const startPromise = controller.start('space-1');
  const run = calls[0];
  run.deferred.resolve(run.handle);
  await startPromise;
  run.notify({ type: 'ready', inviteUrl: VALID_URL, pin: '0123', iceServers: [] });

  run.notify({ type: 'pending', requestId: 'req-1', displayName: 'Alice' });
  run.notify({ type: 'pending', requestId: 'req-2', displayName: 'Alice' });
  assert.deepEqual(
    controller.getState().pendingRequests.map(r => r.requestId),
    ['req-1', 'req-2'],
  );

  // admitted has no requestId and must NOT remove pending requests with the same displayName
  run.notify({ type: 'admitted', peerId: 'peer-0', role: 'viewer', publicKeyB64: 'pk0' });
  assert.deepEqual(
    controller.getState().pendingRequests.map(r => r.requestId),
    ['req-1', 'req-2'],
  );

  // Decide req-1 once; second call is blocked
  const first = await controller.decide('req-1', true);
  const second = await controller.decide('req-1', false);
  assert.equal(first, true);
  assert.equal(second, false);
  assert.deepEqual(run.handle.decisions, [['req-1', true]]);
  assert.deepEqual(
    controller.getState().pendingRequests.map(r => r.requestId),
    ['req-2'],
  );

  // Duplicate pending event for already-decided requestId is ignored
  run.notify({ type: 'pending', requestId: 'req-1', displayName: 'Alice' });
  assert.deepEqual(
    controller.getState().pendingRequests.map(r => r.requestId),
    ['req-2'],
  );

  // Guest leaves before decision
  run.notify({ type: 'left', peerId: 'peer-2', requestId: 'req-2' });
  assert.deepEqual(controller.getState().pendingRequests, []);
  assert.equal(await controller.decide('req-2', true), false);
  assert.deepEqual(run.handle.decisions, [['req-1', true]]);

  // Pending request for decline
  run.notify({ type: 'pending', requestId: 'req-3', displayName: 'Bob' });
  assert.equal(await controller.decide('req-3', false), true);
  assert.deepEqual(run.handle.decisions, [
    ['req-1', true],
    ['req-3', false],
  ]);

  // Decisions after stop are ignored
  run.notify({ type: 'pending', requestId: 'req-4', displayName: 'Eve' });
  controller.stop();
  assert.equal(await controller.decide('req-4', true), false);
  assert.equal(run.handle.decisions.length, 2);
});

test('duplicate start is blocked while starting/ready and allowed again after stop or ended', async () => {
  const { controller, calls } = createHarness();
  const p1 = controller.start('space-1');
  assert.equal(await controller.start('space-1'), false);
  assert.equal(calls.length, 1);

  calls[0].deferred.resolve(calls[0].handle);
  assert.equal(await p1, true);
  calls[0].notify({ type: 'ready', inviteUrl: VALID_URL, pin: '0909', iceServers: [] });
  assert.equal(await controller.start('space-1'), false);
  assert.equal(calls.length, 1);

  // Ended allows restart
  calls[0].notify({ type: 'ended', code: 'SPACE_PAUSED' });
  assert.equal(controller.getState().phase, 'stopped');
  assert.equal(controller.getState().inviteUrl, null);
  assert.equal(controller.getState().pin, null);

  const p2 = controller.start('space-1');
  calls[1].deferred.resolve(calls[1].handle);
  assert.equal(await p2, true);
  assert.equal(calls.length, 2);
});

test('early ended before start Promise resolves clears secrets and closes late handle', async () => {
  const { controller, calls } = createHarness();
  const p1 = controller.start('space-1');
  const run = calls[0];
  run.notify({ type: 'pending', requestId: 'early-req', displayName: 'Guest' });
  run.notify({ type: 'ended', code: 'HOST_AUTH_FAILED' });

  assert.equal(controller.getState().phase, 'error');
  assert.equal(controller.getState().errorCode, 'HOST_AUTH_FAILED');
  assert.equal(controller.getState().inviteUrl, null);
  assert.equal(controller.getState().pin, null);
  assert.deepEqual(controller.getState().pendingRequests, []);

  run.deferred.resolve(run.handle);
  assert.equal(await p1, false);
  assert.equal(run.handle.closedCount, 1);

  // Late rejection case
  const p2 = controller.start('space-1');
  const run2 = calls[1];
  run2.notify({ type: 'ended', code: 'DISCONNECTED' });
  const stateAfterEnd = controller.getState();
  run2.deferred.reject(new Error('late error with secret 9999'));
  assert.equal(await p2, false);
  assert.deepEqual(controller.getState(), stateAfterEnd);
});

test('stop() and dispose() during start close late-resolved handles and emit nothing after dispose', async () => {
  const h1 = createHarness();
  const p1 = h1.controller.start('space-1');
  assert.equal(h1.controller.stop(), true);
  assert.equal(h1.controller.getState().phase, 'stopped');
  h1.calls[0].deferred.resolve(h1.calls[0].handle);
  assert.equal(await p1, false);
  assert.equal(h1.calls[0].handle.closedCount, 1);
  // Late events after stop ignored
  h1.calls[0].notify({ type: 'ready', inviteUrl: VALID_URL, pin: '1234', iceServers: [] });
  assert.equal(h1.controller.getState().phase, 'stopped');
  assert.equal(h1.controller.getState().pin, null);

  const h2 = createHarness();
  const p2 = h2.controller.start('space-1');
  const countBeforeDispose = h2.states.length;
  h2.controller.dispose();
  h2.calls[0].notify({ type: 'ready', inviteUrl: VALID_URL, pin: '5678', iceServers: [] });
  h2.calls[0].onCatalogChanged?.('10');
  h2.calls[0].deferred.resolve(h2.calls[0].handle);
  assert.equal(await p2, false);
  assert.equal(h2.calls[0].handle.closedCount, 1);
  assert.equal(h2.states.length, countBeforeDispose);
  assert.equal(h2.memberRefreshes.length, 0);
  assert.equal(h2.catalogRefreshes.length, 0);
});

test('switching spaces stops active session and ignores late events and catalog notifications from old run', async () => {
  const { controller, calls, catalogRefreshes, memberRefreshes } = createHarness();
  const p1 = controller.start('space-1');
  const run1 = calls[0];
  run1.deferred.resolve(run1.handle);
  await p1;
  run1.notify({ type: 'ready', inviteUrl: VALID_URL, pin: '0007', iceServers: [] });

  assert.equal(controller.switchSpace('space-2'), true);
  assert.equal(run1.handle.closedCount, 1);
  assert.equal(controller.getState().phase, 'idle');
  assert.equal(controller.getState().spaceId, 'space-2');
  assert.equal(controller.getState().inviteUrl, null);
  assert.equal(controller.getState().pin, null);

  // Late events from old run must be ignored
  run1.notify({ type: 'pending', requestId: 'old-req', displayName: 'Old' });
  run1.notify({ type: 'admitted', peerId: 'old-peer', role: 'viewer', publicKeyB64: 'k' });
  run1.notify({ type: 'ready', inviteUrl: VALID_URL, pin: '9999', iceServers: [] });
  run1.onCatalogChanged?.('42');
  assert.equal(controller.getState().phase, 'idle');
  assert.deepEqual(controller.getState().pendingRequests, []);
  assert.deepEqual(controller.getState().connectedPeers, []);
  assert.deepEqual(memberRefreshes, []);
  assert.deepEqual(catalogRefreshes, []);
});

test('start errors are sanitized without leaking secrets and allow retry', async () => {
  assert.equal(sanitizeStartError(new Error('Rotate invitation before hosting')), 'ROTATE_REQUIRED');
  assert.equal(
    sanitizeStartError(new Error(`failed ${VALID_URL} pin=0042 a=candidate:1 sdp=v=0`)),
    'START_FAILED',
  );

  const { controller, calls } = createHarness();
  const p1 = controller.start('space-1');
  calls[0].deferred.reject(new Error(`raw secret leak ${VALID_URL} pin=0042`));
  assert.equal(await p1, false);
  assert.equal(controller.getState().phase, 'error');
  assert.equal(controller.getState().errorCode, 'START_FAILED');
  assert.equal(controller.getState().inviteUrl, null);
  assert.equal(controller.getState().pin, null);
  assert.ok(!JSON.stringify(controller.getState()).includes('0042'));

  // Retry succeeds
  const p2 = controller.start('space-1');
  calls[1].deferred.resolve(calls[1].handle);
  assert.equal(await p2, true);
  calls[1].notify({ type: 'ready', inviteUrl: VALID_URL, pin: '0099', iceServers: [] });
  assert.equal(controller.getState().phase, 'ready');
  assert.equal(controller.getState().pin, '0099');
});

test('onCatalogChanged forwards confirmed move revision only while active and non-DEV refuses start', async () => {
  const nonDev = createHarness(false);
  assert.equal(await nonDev.controller.start('space-1'), false);
  assert.equal(nonDev.controller.getState().phase, 'error');
  assert.equal(nonDev.controller.getState().errorCode, 'UNAVAILABLE');
  assert.equal(nonDev.calls.length, 0);

  const { controller, calls, catalogRefreshes } = createHarness(true);
  const p = controller.start('space-1');
  calls[0].deferred.resolve(calls[0].handle);
  await p;
  calls[0].notify({ type: 'ready', inviteUrl: VALID_URL, pin: '0011', iceServers: [] });
  calls[0].onCatalogChanged?.('55');
  assert.deepEqual(catalogRefreshes, [['space-1', '55']]);

  controller.stop();
  calls[0].onCatalogChanged?.('56');
  assert.deepEqual(catalogRefreshes, [['space-1', '55']]);
});

test('copyHostText copies link and PIN separately and swallows clipboard failures cleanly', async () => {
  const written: string[] = [];
  assert.equal(await copyHostText(VALID_URL, async v => { written.push(v); }), true);
  assert.equal(await copyHostText('0042', async v => { written.push(v); }), true);
  assert.deepEqual(written, [VALID_URL, '0042']);

  assert.equal(await copyHostText(null, async v => { written.push(v); }), false);
  assert.equal(
    await copyHostText('0042', async () => {
      throw new Error('clipboard denied 0042');
    }),
    false,
  );
});
