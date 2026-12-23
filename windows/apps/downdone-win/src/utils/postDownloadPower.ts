export type PostDownloadActionKind = 'sleep' | 'quit' | 'sleepAndQuit';

export interface PostDownloadEvalInput {
  initialized: boolean;
  wasOngoing: boolean;
  isOngoing: boolean;
  prevCompletedJobIds: ReadonlySet<string>;
  completedJobIds: ReadonlySet<string>;
  prevP2pReceiverStatus: string | null;
  p2pReceiverStatus: string | null;
  batchHadCompletion: boolean;
  sleepAfterDownloads: boolean;
  quitAfterDownloads: boolean;
  hasPendingAction: boolean;
}

export interface PostDownloadEvalResult {
  initialized: boolean;
  batchHadCompletion: boolean;
  nextCompletedJobIds: Set<string>;
  nextP2pReceiverStatus: string | null;
  triggerAction: PostDownloadActionKind | null;
  cancelPending: boolean;
}

const ONGOING_JOB_STATUSES = new Set([
  'queued',
  'waitingForDisk',
  'preparing',
  'downloading',
]);

const ONGOING_P2P_STATUSES = new Set([
  'preparing',
  'waiting',
  'connecting',
  'handshaking',
  'transferring',
  'verifying',
]);

export function isJobOngoing(job: { status: string }): boolean {
  return ONGOING_JOB_STATUSES.has(job.status);
}

export function isP2pReceiverOngoing(snap: { status: string } | null): boolean {
  return snap !== null && ONGOING_P2P_STATUSES.has(snap.status);
}

export function resolvePostDownloadAction(
  sleepAfterDownloads: boolean,
  quitAfterDownloads: boolean,
): PostDownloadActionKind | null {
  if (sleepAfterDownloads && quitAfterDownloads) return 'sleepAndQuit';
  if (sleepAfterDownloads) return 'sleep';
  if (quitAfterDownloads) return 'quit';
  return null;
}

export function evaluatePostDownloadTransition(
  input: PostDownloadEvalInput,
): PostDownloadEvalResult {
  const nextCompletedJobIds = new Set(input.completedJobIds);
  const nextP2pReceiverStatus = input.p2pReceiverStatus;

  // Seed initial state on first snapshot so already-completed history never triggers an action.
  if (!input.initialized) {
    return {
      initialized: true,
      batchHadCompletion: false,
      nextCompletedJobIds,
      nextP2pReceiverStatus,
      triggerAction: null,
      cancelPending: false,
    };
  }

  let newlyCompleted = false;
  for (const id of nextCompletedJobIds) {
    if (!input.prevCompletedJobIds.has(id)) {
      newlyCompleted = true;
      break;
    }
  }
  if (
    !newlyCompleted &&
    nextP2pReceiverStatus === 'completed' &&
    input.prevP2pReceiverStatus !== 'completed'
  ) {
    newlyCompleted = true;
  }

  let batchHadCompletion = input.batchHadCompletion || newlyCompleted;
  let triggerAction: PostDownloadActionKind | null = null;
  let cancelPending = false;

  if (input.isOngoing) {
    if (input.hasPendingAction) {
      cancelPending = true;
    }
  } else if (input.wasOngoing || newlyCompleted) {
    if (batchHadCompletion) {
      triggerAction = resolvePostDownloadAction(
        input.sleepAfterDownloads,
        input.quitAfterDownloads,
      );
    }
    batchHadCompletion = false;
  }

  return {
    initialized: true,
    batchHadCompletion,
    nextCompletedJobIds,
    nextP2pReceiverStatus,
    triggerAction,
    cancelPending,
  };
}
