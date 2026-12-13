import assert from 'node:assert/strict';
import test from 'node:test';
import type { StorageItemDto } from '../src/types/ipc.ts';
import {
  cloudPlanBytes,
  cloudPlanFits,
  scanCloudDownloadPlan,
  selectedCloudPlanEntries,
} from '../src/utils/cloudDownloadPlan.ts';

function item(remotePath: string, sizeBytes: number | null, isDirectory = false): StorageItemDto {
  return {
    id: remotePath, remotePath, name: remotePath.split('/').at(-1)!,
    sizeBytes, isDirectory, modifiedAt: null,
  };
}

test('plan retains nested destinations and excludes a whole subtree', async () => {
  const roots = [item('shoot', null, true)];
  const listing: Record<string, StorageItemDto[]> = {
    shoot: [item('shoot/final', null, true), item('shoot/empty', null, true), item('shoot/large', 400)],
    'shoot/final': [item('shoot/final/clip.mov', 70)],
    'shoot/empty': [],
  };
  const entries = await scanCloudDownloadPlan(roots, async (path) => listing[path], new AbortController().signal);
  const selected = selectedCloudPlanEntries(entries, new Set(['shoot/final']));
  assert.deepEqual(selected.map(({ relativePath }) => relativePath), ['shoot/empty', 'shoot/large']);
  assert.equal(cloudPlanBytes(selected), 400);
  assert.equal(cloudPlanFits(cloudPlanBytes(selected), 399), false);
  assert.equal(cloudPlanFits(cloudPlanBytes(selected), 400), true);
  assert.equal(cloudPlanFits(cloudPlanBytes(selected), null), false);
});

test('unknown size, unsafe names and interrupted listing cannot silently produce a usable plan', async () => {
  const controller = new AbortController();
  const plan = await scanCloudDownloadPlan([item('clip.mov', null)], async () => [], controller.signal);
  assert.equal(cloudPlanBytes(plan), null);
  assert.equal(cloudPlanFits(cloudPlanBytes(plan), 1_000), false);
  await assert.rejects(scanCloudDownloadPlan([item('AUX.txt', 1)], async () => [], controller.signal));
  await assert.rejects(scanCloudDownloadPlan([item('shoot', null, true)], async () => {
    controller.abort();
    return [];
  }, controller.signal), { name: 'AbortError' });
});
