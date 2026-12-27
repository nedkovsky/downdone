import test from 'node:test';
import assert from 'node:assert/strict';
import {
  copyHostText,
  isSpaceActionBlockedWhileHosting,
  sanitizeManualApprovalError,
  sanitizeStartError,
  SpaceHostController,
  SpaceLifecycleController,
  SpaceManualApprovalController,
  sanitizeLifecycleError,
} from '../src/p2p/spaceHostController.ts';
import type { SpaceHostEvent } from '../src/p2p/spaceHost.ts';
import type {
  ManualApprovalState,
  SpaceHostHandle,
  SpaceHostSessionState,
  SpaceHostStarter,
  SpaceLifecycleAction,
  SpaceLifecycleState,
} from '../src/p2p/spaceHostController.ts';
import type { SharedSpaceSummaryDto, SpaceLifecycleResultDto } from '../src/types/ipc.ts';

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

function makeSummary(spaceId: string, manualApproval: boolean): SharedSpaceSummaryDto {
  return {
    spaceId,
    title: spaceId,
    organizerDeviceId: 'org-1',
    mode: 'board',
    preferredView: 'board',
    state: 'active',
    manualApproval,
    createdAtMs: 1_000,
    expiresAtMs: 87_400,
    catalogRevision: 1,
    itemCount: 0,
    memberCount: 1,
    activeInviteUrl: VALID_URL,
    activeInviteId: 'inv1',
    isLocalOrganizer: true,
    hostControlStatus: 'available',
  };
}

function createApprovalHarness(isDev = true) {
  const fake = createFakeStarter();
  const saveCalls: Array<{
    spaceId: string;
    enabled: boolean;
    deferred: ReturnType<typeof Promise.withResolvers<SharedSpaceSummaryDto>>;
  }> = [];
  const approvalStates: ManualApprovalState[] = [];
  const savedSummaries: SharedSpaceSummaryDto[] = [];
  const hostStates: SpaceHostSessionState[] = [];

  let hostController!: SpaceHostController;
  const approvalController = new SpaceManualApprovalController({
    isDev,
    save: (spaceId, enabled) => {
      const deferred = Promise.withResolvers<SharedSpaceSummaryDto>();
      saveCalls.push({ spaceId, enabled, deferred });
      return deferred.promise;
    },
    isBlocked: () => isSpaceActionBlockedWhileHosting(hostController.getState().phase),
    onChange: state => approvalStates.push(state),
    onSaved: summary => savedSummaries.push(summary),
  });
  hostController = new SpaceHostController(fake.starter, {
    isDev,
    canStart: spaceId => !approvalController.isSaving(spaceId),
    onChange: state => hostStates.push(state),
  });
  approvalController.switchSpace('space-1');

  return {
    approvalController,
    hostController,
    saveCalls,
    approvalStates,
    savedSummaries,
    hostStates,
    starterCalls: fake.calls,
  };
}

test('manual approval prevents double clicks and blocks start while saving', async () => {
  const h = createApprovalHarness();

  const p1 = h.approvalController.setEnabled('space-1', true);
  assert.equal(await h.approvalController.setEnabled('space-1', false), false);
  assert.equal(h.saveCalls.length, 1);
  assert.equal(h.approvalController.getState().saving, true);

  // Start is blocked synchronously while saving is in flight.
  assert.equal(await h.hostController.start('space-1'), false);
  assert.equal(h.starterCalls.length, 0);
  assert.equal(h.hostController.getState().phase, 'idle');

  h.saveCalls[0].deferred.resolve(makeSummary('space-1', true));
  assert.equal(await p1, true);
  assert.equal(h.approvalController.getState().saving, false);
  assert.equal(h.savedSummaries.length, 1);
  assert.equal(h.savedSummaries[0].manualApproval, true);

  // After save settles, starting succeeds.
  const startPromise = h.hostController.start('space-1');
  assert.equal(h.starterCalls.length, 1);
  assert.equal(h.hostController.getState().phase, 'starting');

  // Toggle is blocked while starting.
  assert.equal(await h.approvalController.setEnabled('space-1', false), false);
  assert.equal(h.saveCalls.length, 1);

  h.starterCalls[0].deferred.resolve(h.starterCalls[0].handle);
  assert.equal(await startPromise, true);
  h.starterCalls[0].notify({ type: 'ready', inviteUrl: VALID_URL, pin: '0042', iceServers: [] });
  assert.equal(h.hostController.getState().phase, 'ready');

  // Toggle is blocked while ready.
  assert.equal(await h.approvalController.setEnabled('space-1', false), false);
  assert.equal(h.saveCalls.length, 1);

  // Stopping unblocks toggling again.
  h.hostController.stop();
  const p2 = h.approvalController.setEnabled('space-1', false);
  assert.equal(h.saveCalls.length, 2);
  h.saveCalls[1].deferred.resolve(makeSummary('space-1', false));
  assert.equal(await p2, true);
  assert.equal(h.savedSummaries[1].manualApproval, false);
});

test('manual approval sanitizes errors, keeps confirmed value, and permits retry', async () => {
  assert.equal(sanitizeManualApprovalError(new Error('UnauthorizedRole')), 'UNAUTHORIZED');
  assert.equal(sanitizeManualApprovalError(new Error('space expired')), 'SPACE_UNAVAILABLE');
  assert.equal(
    sanitizeManualApprovalError(new Error(`db error ${VALID_URL} pin=0042`)),
    'SAVE_FAILED',
  );

  const h = createApprovalHarness();
  const p1 = h.approvalController.setEnabled('space-1', true);
  h.saveCalls[0].deferred.reject(new Error(`boom ${VALID_URL} pin=0042`));
  assert.equal(await p1, false);
  assert.equal(h.approvalController.getState().saving, false);
  assert.equal(h.approvalController.getState().errorCode, 'SAVE_FAILED');
  assert.ok(!JSON.stringify(h.approvalController.getState()).includes('0042'));
  assert.equal(h.savedSummaries.length, 0);

  // Retry succeeds and clears error.
  const p2 = h.approvalController.setEnabled('space-1', true);
  h.saveCalls[1].deferred.resolve(makeSummary('space-1', true));
  assert.equal(await p2, true);
  assert.equal(h.approvalController.getState().errorCode, null);
  assert.equal(h.savedSummaries.length, 1);
  assert.equal(h.savedSummaries[0].manualApproval, true);
});

test('manual approval isolates two boards, ignores late responses, and guards non-DEV/dispose', async () => {
  const nonDev = createApprovalHarness(false);
  assert.equal(await nonDev.approvalController.setEnabled('space-1', true), false);
  assert.equal(nonDev.approvalController.getState().errorCode, 'UNAVAILABLE');
  assert.equal(nonDev.saveCalls.length, 0);

  const h = createApprovalHarness(true);
  const pSpace1 = h.approvalController.setEnabled('space-1', true);
  assert.equal(h.approvalController.isSaving('space-1'), true);

  // Switching to space-2 resets visible state and allows independent save.
  h.approvalController.switchSpace('space-2');
  assert.deepEqual(h.approvalController.getState(), {
    spaceId: 'space-2',
    saving: false,
    errorCode: null,
  });

  const pSpace2 = h.approvalController.setEnabled('space-2', true);
  assert.equal(h.saveCalls.length, 2);

  // Switching back to space-1 while space-1 save is still in flight keeps saving guard.
  h.approvalController.switchSpace('space-1');
  assert.equal(h.approvalController.getState().saving, true);
  assert.equal(await h.approvalController.setEnabled('space-1', false), false);
  assert.equal(await h.hostController.start('space-1'), false);

  // Late response for space-2 is dropped while space-1 is active.
  h.saveCalls[1].deferred.resolve(makeSummary('space-2', true));
  assert.equal(await pSpace2, false);
  assert.equal(h.savedSummaries.length, 0);
  assert.equal(h.approvalController.getState().spaceId, 'space-1');
  assert.equal(h.approvalController.getState().saving, true);

  // Switch back to space-2 before space-1 fails: late error must not touch space-2.
  h.approvalController.switchSpace('space-2');
  h.saveCalls[0].deferred.reject(new Error('UnauthorizedRole'));
  assert.equal(await pSpace1, false);
  assert.deepEqual(h.approvalController.getState(), {
    spaceId: 'space-2',
    saving: false,
    errorCode: null,
  });

  // Dispose ignores late resolve/reject.
  const pDisposed = h.approvalController.setEnabled('space-2', false);
  const countBeforeDispose = h.approvalStates.length;
  h.approvalController.dispose();
  h.saveCalls[2].deferred.resolve(makeSummary('space-2', false));
  assert.equal(await pDisposed, false);
  assert.equal(h.approvalStates.length, countBeforeDispose);
  assert.equal(h.savedSummaries.length, 0);
});

test('SpaceLifecycleController blocks overlapping start/approval, isolates space switches, and sanitizes errors', async () => {
  assert.equal(sanitizeLifecycleError({ code: 'LOCAL_PERSIST_FAILED', message: 'secret' }), 'LOCAL_PERSIST_FAILED');
  assert.equal(sanitizeLifecycleError({ code: 'HOST_CREDENTIAL_MISSING', message: 'x' }), 'HOST_CREDENTIAL_MISSING');
  assert.equal(sanitizeLifecycleError({ code: 'REGISTRATION_UNCERTAIN', message: 'x' }), 'REGISTRATION_UNCERTAIN');
  assert.equal(sanitizeLifecycleError({ code: 'SECRET_STORE_UNAVAILABLE', message: 'x' }), 'SECRET_STORE_UNAVAILABLE');
  assert.equal(sanitizeLifecycleError({ code: 'ROOM_NOT_FOUND', message: 'x' }), 'ROOM_NOT_FOUND');
  assert.equal(sanitizeLifecycleError({ code: 'REDIRECT_BLOCKED', message: 'x' }), 'REDIRECT_BLOCKED');
  assert.equal(sanitizeLifecycleError({ code: 'NETWORK_ERROR', message: 'x' }), 'NETWORK_ERROR');
  assert.equal(sanitizeLifecycleError(new Error(`boom ${VALID_URL} pin=0042`)), 'ACTION_FAILED');

  const fake = createFakeStarter();
  const states: SpaceLifecycleState[] = [];
  const completed: Array<[string, SpaceLifecycleAction, SpaceLifecycleResultDto]> = [];
  const lifecycle = new SpaceLifecycleController({
    isDev: true,
    onChange: s => states.push(s),
    onCompleted: (sid, action, res) => completed.push([sid, action, res]),
  });
  let host!: SpaceHostController;
  const approval = new SpaceManualApprovalController({
    isDev: true,
    save: async () => makeSummary('space-1', true),
    isBlocked: () =>
      isSpaceActionBlockedWhileHosting(host.getState().phase)
      || lifecycle.isBusy(lifecycle.getState().spaceId),
    onChange: () => {},
    onSaved: () => {},
  });
  host = new SpaceHostController(fake.starter, {
    isDev: true,
    canStart: sid => !lifecycle.isBusy(sid) && !approval.isSaving(sid),
    onChange: () => {},
  });

  lifecycle.switchSpace('space-1');
  approval.switchSpace('space-1');

  // Start host and verify local stop never triggers lifecycle pause.
  const startP = host.start('space-1');
  fake.calls[0].deferred.resolve(fake.calls[0].handle);
  await startP;
  fake.calls[0].notify({ type: 'ready', inviteUrl: VALID_URL, pin: '0042', iceServers: [] });
  host.stop();
  assert.equal(completed.length, 0);

  // While pause is in flight for space-1: duplicate action, start, and manual approval are blocked.
  const pauseDeferred = Promise.withResolvers<SpaceLifecycleResultDto>();
  const pausePromise = lifecycle.run('space-1', 'pause', () => pauseDeferred.promise);
  assert.equal(lifecycle.isBusy('space-1'), true);
  assert.equal(await lifecycle.run('space-1', 'delete', async () => ({
    scope: 'remote', serverConfirmed: true, detail: null,
  })), false);
  assert.equal(await host.start('space-1'), false);
  assert.equal(await approval.setEnabled('space-1', true), false);

  // Switching to space-2 isolates UI state from late space-1 completion/failure.
  lifecycle.switchSpace('space-2');
  assert.deepEqual(lifecycle.getState(), {
    spaceId: 'space-2',
    busyAction: null,
    errorCode: null,
    lastOutcome: null,
  });

  // Switching back to space-1 while still in flight restores busyAction.
  lifecycle.switchSpace('space-1');
  assert.equal(lifecycle.getState().busyAction, 'pause');

  // Late failure on space-1 while viewing space-2 does not touch space-2.
  lifecycle.switchSpace('space-2');
  pauseDeferred.reject({ code: 'LOCAL_PERSIST_FAILED', message: 'disk read only' });
  assert.equal(await pausePromise, false);
  assert.deepEqual(lifecycle.getState(), {
    spaceId: 'space-2',
    busyAction: null,
    errorCode: null,
    lastOutcome: null,
  });
  assert.equal(lifecycle.isBusy('space-1'), false);

  // Retry succeeds on space-1 and records confirmed outcome.
  lifecycle.switchSpace('space-1');
  const ok = await lifecycle.run('space-1', 'pause', async () => ({
    scope: 'remote', serverConfirmed: true, detail: null,
  }));
  assert.equal(ok, true);
  assert.deepEqual(lifecycle.getState().lastOutcome, {
    action: 'pause',
    scope: 'remote',
    serverConfirmed: true,
  });
  assert.equal(completed.length, 1);

  // Non-DEV rejects lifecycle actions.
  const nonDev = new SpaceLifecycleController({ isDev: false, onChange: () => {} });
  nonDev.switchSpace('space-1');
  assert.equal(await nonDev.run('space-1', 'pause', async () => ({
    scope: 'remote', serverConfirmed: true, detail: null,
  })), false);
  assert.equal(nonDev.getState().errorCode, 'UNAVAILABLE');
});
