import test from 'node:test';
import assert from 'node:assert/strict';
import { hasActiveTransfers, UpdateController } from '../src/updates/controller.ts';
import type { UpdateHandle, UpdateState } from '../src/updates/controller.ts';

function deferred<T>() { let resolve!: (value: T) => void; let reject!: (error: Error) => void; const promise = new Promise<T>((yes, no) => { resolve = yes; reject = no; }); return { promise, resolve, reject }; }
function harness() {
  let state: UpdateState;
  let active = false;
  let downloads = 0, installs = 0, closes = 0, checks = 0;
  const handle: UpdateHandle = {
    version: '1.0.6', body: '<script>plain text release notes</script>',
    download: async () => { downloads++; },
    install: async options => { assert.equal(options.restartAfterInstall, true); installs++; },
    close: async () => { closes++; },
  };
  const controller = new UpdateController(async () => { checks++; return handle; }, async () => active, value => { state = value; });
  return { controller, handle, get state() { return state; }, set active(value: boolean) { active = value; }, get counts() { return { downloads, installs, closes, checks }; } };
}

test('checking announces an update without downloading or installing it', async () => {
  const h = harness(); h.controller.setCurrentVersion('1.0.5'); await h.controller.check();
  assert.equal(h.state.phase, 'available'); assert.equal(h.state.availableVersion, '1.0.6'); assert.equal(h.state.currentVersion, '1.0.5');
  assert.deepEqual(h.counts, { checks: 1, downloads: 0, installs: 0, closes: 0 }); h.controller.dispose();
});
test('update labels omit a zero patch without changing the native update version', async () => {
  const h = harness();
  h.handle.version = '1.2.0';
  h.controller.setCurrentVersion('1.1.0');
  await h.controller.check();
  assert.equal(h.state.currentVersion, '1.1');
  assert.equal(h.state.availableVersion, '1.2');
  assert.equal(h.handle.version, '1.2.0');
  h.controller.dispose();
});
test('only a verified download can lead to installation', async () => {
  const h = harness(); const verified = deferred<void>();
  h.handle.download = async event => { event?.({ event: 'Started', data: { contentLength: 100 } }); event?.({ event: 'Progress', data: { chunkLength: 100 } }); event?.({ event: 'Finished' }); await verified.promise; };
  await h.controller.check(); const installing = h.controller.install(); await new Promise(resolve => setImmediate(resolve));
  assert.equal(h.state.phase, 'downloading'); assert.equal(h.state.downloaded, 100); assert.equal(h.counts.installs, 0);
  verified.resolve(); await installing; assert.equal(h.counts.installs, 1); h.controller.dispose();
});
test('signature verification failure never launches the installer', async () => {
  const h = harness(); h.handle.download = async () => { throw new Error('invalid signature'); };
  await h.controller.check(); await h.controller.install();
  assert.equal(h.counts.installs, 0); assert.equal(h.state.error, 'download'); assert.equal(h.state.phase, 'available'); h.controller.dispose();
});
test('active work blocks both download and installation', async () => {
  const h = harness(); await h.controller.check(); h.active = true; await h.controller.install();
  assert.equal(h.counts.downloads, 0); assert.equal(h.counts.installs, 0); assert.equal(h.state.error, 'busy'); h.controller.dispose();
});
test('a transfer started during download defers installation, reusing verified bytes later', async () => {
  const h = harness(); h.handle.download = async () => { h.active = true; };
  await h.controller.check(); await h.controller.install();
  assert.equal(h.state.phase, 'ready'); assert.equal(h.state.error, 'busy'); assert.equal(h.counts.installs, 0);
  h.active = false; h.handle.download = async () => { assert.fail('verified installer was downloaded again'); }; await h.controller.install();
  assert.equal(h.counts.installs, 1); h.controller.dispose();
});
test('overlapping operations are ignored', async () => {
  const wait = deferred<UpdateHandle | null>(); let checks = 0; let state: UpdateState | undefined;
  const controller = new UpdateController(() => { checks++; return wait.promise; }, async () => false, value => { state = value; });
  const first = controller.check(); await controller.check(); await controller.install();
  assert.equal(checks, 1); wait.resolve(null); await first; assert.equal(state?.phase, 'current'); controller.dispose();
});
test('failed checks retain the previously available update', async () => {
  const h = harness(); let fail = false; let state: UpdateState | undefined;
  const controller = new UpdateController(async () => { if (fail) throw new Error('offline'); return h.handle; }, async () => false, value => { state = value; });
  await controller.check(); fail = true; await controller.check();
  assert.equal(state?.availableVersion, '1.0.6'); assert.equal(state?.error, 'check'); await controller.install(); assert.equal(h.counts.installs, 1); controller.dispose();
});
test('disposal during a check closes late resources without notifying an unmounted view', async () => {
  const h = harness(); const wait = deferred<UpdateHandle | null>(); let changes = 0;
  const controller = new UpdateController(() => wait.promise, async () => false, () => { changes++; });
  const pending = controller.check(); controller.dispose(); wait.resolve(h.handle); await pending;
  assert.equal(changes, 1); assert.equal(h.counts.closes, 1); assert.equal(h.counts.installs, 0);
});
test('disposal during download prevents installation', async () => {
  const h = harness(); const wait = deferred<void>(); h.handle.download = () => wait.promise;
  await h.controller.check(); const pending = h.controller.install(); await new Promise(resolve => setImmediate(resolve));
  h.controller.dispose(); wait.resolve(); await pending; assert.equal(h.counts.installs, 0); assert.equal(h.counts.closes, 1);
});
test('install errors permit retry without redownloading a verified artifact', async () => {
  const h = harness(); const install = h.handle.install; h.handle.install = async () => { throw new Error('installer unavailable'); };
  await h.controller.check(); await h.controller.install(); assert.equal(h.state.error, 'install');
  h.handle.install = install; await h.controller.install(); assert.equal(h.counts.downloads, 1); assert.equal(h.counts.installs, 1); h.controller.dispose();
});
test('activity detection blocks queued downloads, pending offers and ongoing local transfers', () => {
  const idle = { incoming: [], transfers: [{ status: 'completed' }, { status: 'cancelled' }, { status: 'failed' }] };
  assert.equal(hasActiveTransfers([{ status: 'paused' }, { status: 'interrupted' }], idle, false), false);
  for (const status of ['queued', 'preparing', 'downloading']) assert.equal(hasActiveTransfers([{ status }], idle, false), true);
  for (const status of ['awaitingApproval', 'connecting', 'waitingForReceiver', 'waitingForSender', 'transferring']) assert.equal(hasActiveTransfers([], { incoming: [], transfers: [{ status }] }, false), true);
  assert.equal(hasActiveTransfers([], { incoming: [{}], transfers: [] }, false), true);
  assert.equal(hasActiveTransfers([], idle, true), true);
});
