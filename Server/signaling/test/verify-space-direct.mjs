import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { verifyGrant, validateDirectSignal, verifyDirectSignal } from '../public/assets/space-direct.js';
import { createTransferGuest } from '../public/assets/space-transfer.js';

const fixture = JSON.parse(readFileSync(new URL('../../../fixtures/stage7/space-fixtures.json', import.meta.url)));
const grant = { ...fixture.transfer_grant };
for (const k of ['issued_at_ms', 'expires_at_ms', 'access_generation']) grant[k] = String(grant[k]);
await verifyGrant(grant, fixture.organizer_public_key_b64);
for (const change of [{ item_id: 'other' }, { access_generation: '02' }, { local_path: 'private' },
  { access_generation: '18446744073709551616' }, { expires_at_ms: grant.issued_at_ms }]) {
  await assert.rejects(verifyGrant({ ...grant, ...change }, fixture.organizer_public_key_b64));
}
const frame = { type: 'SPACE_TRANSFER_SIGNAL', transfer_id: grant.transfer_id, grant_id: grant.grant_id,
  kind: 'ice', payload: 'candidate:1 1 UDP 10 127.0.0.1 12345 typ host', signature_b64: grant.signature_b64 };
assert.ok(validateDirectSignal(frame));
for (const change of [{payload: frame.payload + ' typ relay'}, {payload: 'x'.repeat(32769)}, {path: '/private'}]) {
  assert.equal(validateDirectSignal({...frame, ...change}), false);
}
await assert.rejects(verifyDirectSignal(frame, grant, grant.owner_device_id, fixture.organizer_public_key_b64));
const sent = [];
let verified = true;
const guest = createTransferGuest({ spaceId: 's', selfId: 'r', organizerId: 'a',
  organizerPublicKeyB64: fixture.organizer_public_key_b64, owner: () => 'b',
  status: () => ({ isOriginalVerified: verified, contentVersion: 'v1' }), send: f => sent.push(f) });
const catalog = { space_id: 's', catalog_version: 2, file_status_version: 1, transfer_control_version: 1, access_generation: '1' };
guest.configure(catalog);
assert.equal(guest.requestTransfer('item'), null);
guest.configure({...catalog, direct_link_version: 1});
guest.configure({...catalog, direct_link_version: 1});
assert.equal(sent.length, 2);
const id = guest.requestTransfer('item');
assert.ok(id);
assert.equal(guest.requestTransfer('item'), id);
verified = false;
guest.reconcile();
assert.equal(sent.at(-1).type, 'SPACE_TRANSFER_CANCEL');
assert.equal(guest.cancelTransfer(id), false);
guest.close();
console.log('PASS direct grant, ICE bounds, subscriptions, cancellation');

// Shared card / queue identities, bounded streaming, version-bound resumption,
// lease rollover, removal, zero-length files, bad offsets and digest failures.
const { createFileDownloads } = await import('../public/assets/space-transfer.js');
const { createHash } = await import('node:crypto');
const sha = input => createHash('sha256').update(input).digest('hex');
const source = Buffer.alloc(12293, 97);
let version = 'a', next = 0;
const pulls = [], cancelled = [], changes = [];
const downloads = createFileDownloads({
  status: () => ({ isOriginalVerified: verified, contentVersion: version }),
  request: () => String(++next), cancel: key => cancelled.push(key), onChange: s => changes.push(s),
});
const card = downloads.api, queue = downloads.api;
const state = key => queue.fileDownloads().find(t => t.id === key);
verified = true;
const first = await card.downloadFile('a', { size: source.length, sha256: sha(source) });
assert.ok(first);
assert.equal(await queue.downloadFile('a'), first);
assert.equal(next, 1);
downloads.ready('1', n => pulls.push(n));
assert.equal(queue.pauseDownload(first), true);
await downloads.receive('1', ['data', '0', source.subarray(0, 12288).toString('base64')]);
assert.deepEqual(pulls, [0]);
assert.equal(state(first).bytes, 12288);
assert.equal(state(first).state, 'paused');
assert.ok(await card.resumeDownload(first));
assert.deepEqual(pulls, [0, 12288]);
downloads.disconnect('1');
await assert.rejects(downloads.receive('1', ['data', '12288', 'YQ==']));
assert.ok(await queue.resumeDownload(first));
downloads.ready('2', n => pulls.push(n));
assert.equal(pulls.at(-1), 12288);
await downloads.receive('2', ['data', '12288', source.subarray(12288).toString('base64')]);
assert.equal(card.downloadResult(first), undefined);
downloads.ready('2', n => pulls.push(n));
assert.equal(pulls.at(-1), source.length);
await downloads.receive('2', ['end', String(source.length), sha(source)]);
assert.equal(state(first).state, 'completed');
assert.equal(state(first).sha256, sha(source));
assert.deepEqual(Buffer.from(await card.downloadResult(first).arrayBuffer()), source);
assert.ok(changes.some(s => s.speed > 0));
assert.ok(queue.forgetDownload(first));
for (const [size, frame] of [[0, ['end','0', '0'.repeat(64)]], [1, ['data','1','YQ==']],
  [1, ['data','0','YQ']], [1, ['end','0',sha('')]], [3,['data','0','YQ==']]]) {
  const id = await card.downloadFile('a', {size});
  downloads.ready(String(next), () => {});
  await downloads.receive(String(next), frame);
  assert.equal(state(id).state, 'failed');
  assert.equal(card.downloadResult(id), undefined);
}
const empty = await queue.downloadFile('empty', {size: 0});
downloads.ready(String(next), () => {});
await downloads.receive(String(next), ['end','0',sha('')]);
assert.equal(card.downloadResult(empty).size, 0);
const large = 129 * 1024 * 1024;
assert.equal(await card.downloadFile('big', {size: large}), null);
let aborted = false;
const active = await card.downloadFile('big', {size: large}, { abort() { aborted = true; } });
assert.ok(active);
downloads.ready(String(next), () => {});
downloads.disconnect(String(next));
version = 'b';
assert.equal(await queue.resumeDownload(active), false);
assert.ok(card.cancelDownload(active));
await Promise.resolve();
assert.ok(aborted);
assert.equal(state(active).state, 'cancelled');
assert.ok(cancelled.includes('2'));
downloads.close();
console.log('PASS shared downloads, lease rollover, pause, reconnect, version, SHA-256, cancellation and size limits');
