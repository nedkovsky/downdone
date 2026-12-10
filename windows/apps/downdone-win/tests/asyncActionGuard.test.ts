import test from 'node:test';
import assert from 'node:assert/strict';
import { createAsyncActionGuard } from '../src/utils/asyncActionGuard.ts';

function deferred() {
  let resolve!: () => void;
  let reject!: (error: Error) => void;
  const promise = new Promise<void>((yes, no) => {
    resolve = yes;
    reject = no;
  });
  return { promise, resolve, reject };
}

test('pending action blocks a double click and clears in finally', async () => {
  const guard = createAsyncActionGuard();
  const wait = deferred();
  let started = 0;
  const first = guard.run(async () => {
    started += 1;
    await wait.promise;
  });
  assert.equal(guard.pending, true);
  const second = await guard.run(async () => {
    started += 1;
  });
  assert.equal(second, false);
  assert.equal(started, 1);
  wait.resolve();
  assert.equal(await first, true);
  assert.equal(guard.pending, false);
});

test('a failed action surfaces the error and leaves the guard reusable', async () => {
  const guard = createAsyncActionGuard();
  await assert.rejects(
    guard.run(async () => {
      throw new Error('zip failed');
    }),
    /zip failed/,
  );
  assert.equal(guard.pending, false);
  assert.equal(await guard.run(async () => {}), true);
  assert.equal(guard.pending, false);
});
