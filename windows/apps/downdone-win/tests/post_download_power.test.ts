import assert from 'node:assert/strict';
import test from 'node:test';
import {
  evaluatePostDownloadTransition,
  isJobOngoing,
  isP2pReceiverOngoing,
  resolvePostDownloadAction,
} from '../src/utils/postDownloadPower.ts';

test('postDownloadPower identifies ongoing download and P2P receiver statuses', () => {
  assert.equal(isJobOngoing({ status: 'queued' }), true);
  assert.equal(isJobOngoing({ status: 'waitingForDisk' }), true);
  assert.equal(isJobOngoing({ status: 'preparing' }), true);
  assert.equal(isJobOngoing({ status: 'downloading' }), true);
  assert.equal(isJobOngoing({ status: 'paused' }), false);
  assert.equal(isJobOngoing({ status: 'completed' }), false);
  assert.equal(isJobOngoing({ status: 'failed' }), false);
  assert.equal(isJobOngoing({ status: 'cancelled' }), false);

  assert.equal(isP2pReceiverOngoing(null), false);
  assert.equal(isP2pReceiverOngoing({ status: 'idle' }), false);
  assert.equal(isP2pReceiverOngoing({ status: 'completed' }), false);
  assert.equal(isP2pReceiverOngoing({ status: 'connecting' }), true);
  assert.equal(isP2pReceiverOngoing({ status: 'transferring' }), true);
  assert.equal(isP2pReceiverOngoing({ status: 'verifying' }), true);
});

test('postDownloadPower resolves combined post-download action kinds', () => {
  assert.equal(resolvePostDownloadAction(false, false), null);
  assert.equal(resolvePostDownloadAction(true, false), 'sleep');
  assert.equal(resolvePostDownloadAction(false, true), 'quit');
  assert.equal(resolvePostDownloadAction(true, true), 'sleepAndQuit');
});

test('postDownloadPower does not trigger on initial history snapshot at launch', () => {
  const res = evaluatePostDownloadTransition({
    initialized: false,
    wasOngoing: false,
    isOngoing: false,
    prevCompletedJobIds: new Set(),
    completedJobIds: new Set(['hist-1', 'hist-2']),
    prevP2pReceiverStatus: null,
    p2pReceiverStatus: null,
    batchHadCompletion: false,
    sleepAfterDownloads: true,
    quitAfterDownloads: true,
    hasPendingAction: false,
  });
  assert.equal(res.initialized, true);
  assert.equal(res.triggerAction, null);
  assert.equal(res.batchHadCompletion, false);
  assert.equal(res.nextCompletedJobIds.has('hist-1'), true);
});

test('postDownloadPower does not trigger when queue stops without completion', () => {
  const res = evaluatePostDownloadTransition({
    initialized: true,
    wasOngoing: true,
    isOngoing: false,
    prevCompletedJobIds: new Set(['hist-1']),
    completedJobIds: new Set(['hist-1']),
    prevP2pReceiverStatus: null,
    p2pReceiverStatus: null,
    batchHadCompletion: false,
    sleepAfterDownloads: true,
    quitAfterDownloads: true,
    hasPendingAction: false,
  });
  assert.equal(res.triggerAction, null);
  assert.equal(res.batchHadCompletion, false);
});

test('postDownloadPower triggers sleepAndQuit when a download completes and queue drains', () => {
  const res = evaluatePostDownloadTransition({
    initialized: true,
    wasOngoing: true,
    isOngoing: false,
    prevCompletedJobIds: new Set(['hist-1']),
    completedJobIds: new Set(['hist-1', 'job-2']),
    prevP2pReceiverStatus: null,
    p2pReceiverStatus: null,
    batchHadCompletion: false,
    sleepAfterDownloads: true,
    quitAfterDownloads: true,
    hasPendingAction: false,
  });
  assert.equal(res.triggerAction, 'sleepAndQuit');
  assert.equal(res.batchHadCompletion, false);
});

test('postDownloadPower cancels a pending countdown when new download work starts', () => {
  const res = evaluatePostDownloadTransition({
    initialized: true,
    wasOngoing: false,
    isOngoing: true,
    prevCompletedJobIds: new Set(['job-1']),
    completedJobIds: new Set(['job-1']),
    prevP2pReceiverStatus: null,
    p2pReceiverStatus: null,
    batchHadCompletion: false,
    sleepAfterDownloads: true,
    quitAfterDownloads: false,
    hasPendingAction: true,
  });
  assert.equal(res.cancelPending, true);
  assert.equal(res.triggerAction, null);
});

test('postDownloadPower triggers when a P2P receiver completes directly', () => {
  const res = evaluatePostDownloadTransition({
    initialized: true,
    wasOngoing: true,
    isOngoing: false,
    prevCompletedJobIds: new Set(),
    completedJobIds: new Set(),
    prevP2pReceiverStatus: 'verifying',
    p2pReceiverStatus: 'completed',
    batchHadCompletion: false,
    sleepAfterDownloads: false,
    quitAfterDownloads: true,
    hasPendingAction: false,
  });
  assert.equal(res.triggerAction, 'quit');
});
