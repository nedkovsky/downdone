import test from 'node:test';
import assert from 'node:assert/strict';
import { createFileDownloads } from '../../../../Server/signaling/public/assets/space-transfer.js';
import { getSpaceJobs, onSpaceDownload, spaceJobAction, spaceBulkAction,
  startSpaceDownload, trackSpaceActivity, spaceSessionBusy } from '../src/p2p/spaceDownloads.ts';

test('Space card and main queue share progress, pause, resume and cancel without native IPC', async () => {
  const active = trackSpaceActivity();
  active(true);
  assert.equal(spaceSessionBusy(), true);
  const queue = createFileDownloads({
    status: () => ({ isOriginalVerified: true, contentVersion: 'v1' }),
    request: () => 'link', cancel() {}, onChange: onSpaceDownload,
  });
  const card = () => startSpaceDownload(queue.api, 'item', 'original.bin', 3);
  const id = await card();
  assert.ok(id);
  assert.equal(await card(), id);
  assert.equal(getSpaceJobs().length, 1);
  const offsets: number[] = [];
  queue.ready('link', offset => offsets.push(offset));
  await queue.receive('link', ['data', '0', 'YWJj']);
  const unexpected = async () => { throw new Error('unexpected native action'); };
  await spaceJobAction(id, 'pause', unexpected);
  assert.equal(queue.api.fileDownloads()[0].state, 'paused');
  assert.equal(getSpaceJobs()[0].downloadedBytes, 3);
  assert.equal(getSpaceJobs()[0].id, id);
  assert.ok(await queue.api.resumeDownload(id));
  assert.equal(getSpaceJobs()[0].status, 'downloading');
  assert.deepEqual(offsets, [0, 3]);
  await spaceJobAction(id, 'cancel', unexpected);
  assert.equal(getSpaceJobs()[0].status, 'cancelled');
  let calls = 0;
  await spaceBulkAction('remove', async () => { calls++; });
  assert.equal(calls, 1);
  assert.equal(getSpaceJobs().length, 0);
  assert.equal(queue.api.fileDownloads().length, 0);
  active(false);
  assert.equal(spaceSessionBusy(), false);
  queue.close();
});
