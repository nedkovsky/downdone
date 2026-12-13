import test from 'node:test';
import assert from 'node:assert/strict';
import { createOpenTargetPump } from '../src/utils/openTargetPump.ts';

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((yes) => { resolve = yes; });
  return { promise, resolve };
}

test('startup and second-instance targets are delivered one at a time', async () => {
  const queue = ['startup', 'second'];
  let busy = false;
  const applied: string[] = [];
  const pump = createOpenTargetPump(
    async () => queue.shift() ?? null,
    (target) => { busy = true; applied.push(target); },
    () => !busy,
  );
  await pump();
  assert.deepEqual(applied, ['startup']);
  await pump();
  assert.deepEqual(applied, ['startup']);
  busy = false;
  await pump();
  assert.deepEqual(applied, ['startup', 'second']);
  assert.deepEqual(queue, []);
});

test('a manual dialog blocks the queue until it becomes idle', async () => {
  const queue = ['queued'];
  let busy = true;
  let takes = 0;
  const applied: string[] = [];
  const pump = createOpenTargetPump(
    async () => { takes += 1; return queue.shift() ?? null; },
    (target) => applied.push(target),
    () => !busy,
  );
  await pump();
  assert.equal(takes, 0);
  busy = false;
  await pump();
  assert.equal(takes, 1);
  assert.deepEqual(applied, ['queued']);
});

test('a notification during an in-flight null take retries the queue', async () => {
  const wait = deferred<string | null>();
  const queue = ['late'];
  let takes = 0;
  const applied: string[] = [];
  const pump = createOpenTargetPump(
    () => {
      takes += 1;
      return takes === 1 ? wait.promise : Promise.resolve(queue.shift() ?? null);
    },
    (target) => { applied.push(target); },
    () => true,
  );
  const first = pump();
  const notify = pump();
  wait.resolve(null);
  await Promise.all([first, notify]);
  assert.equal(takes, 2);
  assert.deepEqual(applied, ['late']);
  assert.deepEqual(queue, []);
});

test('a target received while a dialog opens during await is retained until idle', async () => {
  const wait = deferred<string | null>();
  let busy = false;
  const applied: string[] = [];
  const pump = createOpenTargetPump(
    () => wait.promise,
    (target) => { busy = true; applied.push(target); },
    () => !busy,
  );
  const first = pump();
  busy = true;
  wait.resolve('queued-while-busy');
  await first;
  assert.deepEqual(applied, []);
  busy = false;
  await pump();
  assert.deepEqual(applied, ['queued-while-busy']);
  await pump();
  assert.deepEqual(applied, ['queued-while-busy']);
});

test('concurrent notifications do not take twice while a drain is in flight', async () => {
  const wait = deferred<string | null>();
  let busy = false;
  let takes = 0;
  const applied: string[] = [];
  const pump = createOpenTargetPump(
    () => { takes += 1; return takes === 1 ? wait.promise : Promise.resolve('next'); },
    (target) => { busy = true; applied.push(target); },
    () => !busy,
  );
  const first = pump();
  const second = pump();
  wait.resolve('only-once');
  await Promise.all([first, second]);
  assert.equal(takes, 1);
  assert.deepEqual(applied, ['only-once']);
  busy = false;
  await pump();
  assert.equal(takes, 2);
  assert.deepEqual(applied, ['only-once', 'next']);
});
