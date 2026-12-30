import type { DownloadAPI, DownloadSnapshot } from '../../../../../Server/signaling/public/assets/space-transfer.js';
import type { DownloadJobDto } from '../types/ipc.ts';

// Native snapshot refreshes replace the Rust list. Keep renderer-owned RTC
// jobs in a separate store and combine both lists at the App boundary.
type Entry = { owner: WeakRef<DownloadAPI>; job: DownloadJobDto; queue?: DownloadAPI; browserSave: boolean };
// A sender or relay of signaling may have no local download job at all.
// Navigation should not tear down that session while another peer is reading.
const activeSessions = new Set<symbol>();
export const spaceSessionBusy = () => activeSessions.size > 0;
export function trackSpaceActivity() {
  const session = Symbol();
  return (active: boolean) => {
    const previous = spaceSessionBusy();
    if (active) activeSessions.add(session);
    else activeSessions.delete(session);
    if (previous !== spaceSessionBusy()) publish();
  };
}
const entries = new Map<string, Entry>();
const listeners = new Set<() => void>();
let snapshot: DownloadJobDto[] = [];
export const getSpaceJobs = () => snapshot;
export function subscribeSpaceJobs(listener: () => void) {
  listeners.add(listener);
  return () => { listeners.delete(listener); };
}
function publish() {
  snapshot = Array.from(entries.values(), entry => entry.job);
  for (const listener of listeners) listener();
}

export function onSpaceDownload(s: DownloadSnapshot) {
  const entry = entries.get(s.id);
  if (!entry?.queue) return;
  const status = s.state === 'receiving' ? 'downloading' : s.state === 'connecting' ? 'preparing' : s.state;
  const active = status === 'preparing' || status === 'downloading';
  const terminal = !active && status !== 'paused';
  const bytesOnly = status === 'downloading' && entry.job.status === status;
  entry.job = { ...entry.job, status, downloadedBytes: s.bytes, totalBytes: s.total,
    speedBytesPerSec: s.speed, etaSeconds: s.speed > 0 ? Math.ceil((s.total - s.bytes) / s.speed) : null,
    errorMessage: s.error ?? null, canPause: active, canResume: status === 'paused', canCancel: !terminal,
    finishedAt: terminal ? new Date().toISOString() : null };
  if (terminal) {
    const result = entry.queue.downloadResult(s.id);
    entry.queue = undefined; // history must not retain a closed room or its credentials
    if (status === 'completed' && entry.browserSave && result) {
      const url = URL.createObjectURL(result);
      try {
        const anchor = document.createElement('a');
        anchor.download = entry.job.name;
        anchor.href = url;
        anchor.click();
      } finally {
        setTimeout(() => URL.revokeObjectURL(url), 1000);
      }
    }
  }
  if (!bytesOnly) publish();
  else if (!progressTimer) progressTimer = setTimeout(() => {
    progressTimer = undefined;
    publish();
  }, 100);
}
let progressTimer: ReturnType<typeof setTimeout> | undefined;

export async function startSpaceDownload(
  queue: DownloadAPI, itemId: string, name: string, size: number, writer?: WritableStreamDefaultWriter<Uint8Array>,
) {
  const id = await queue.downloadFile(itemId, { size }, writer);
  if (!id || entries.has(id)) {
    await writer?.abort();
    return id;
  }
  const current = queue.fileDownloads().find(row => row.id === id);
  if (!current) return null;
  const job: DownloadJobDto = {
    id, name, accountId: '', accountDisplayName: '', engineKind: 'P2P', direction: 'download',
    isUpload: false, uploadNeedsReconnect: false, isDirectory: false, destinationPath: name,
    destinationExists: false, status: 'preparing', downloadedBytes: 0, totalBytes: size,
    speedBytesPerSec: null, etaSeconds: null, errorMessage: null, createdAt: new Date().toISOString(),
    finishedAt: null, canRetry: false, canRedownload: false, canPause: false, canResume: false,
    canCancel: true, providerLabel: 'DownDone Spaces', torrentPeers: null, torrentSeeders: null,
    torrentPrivacy: null, uploadSpeedBytesPerSec: null, shareRatio: null, isSeeding: false,
    canStopSeeding: false, thumbnailUrl: null,
  };
  entries.set(id, { owner: new WeakRef(queue), job, queue, browserSave: !writer });
  onSpaceDownload(current);
  return id;
}

type Action = 'pause' | 'resume' | 'cancel' | 'remove';
export async function spaceJobAction(id: string, action: Action, fallback: () => Promise<void>) {
  const entry = entries.get(id);
  if (!entry) return fallback();
  if (action === 'pause') entry.queue?.pauseDownload(id);
  if (action === 'resume') await entry.queue?.resumeDownload(id);
  if (action === 'cancel') entry.queue?.cancelDownload(id);
  if (action === 'remove' && !entry.queue) {
    entry.owner.deref()?.forgetDownload(id);
    entries.delete(id);
    publish();
  }
}
export async function spaceBulkAction(action: Action | 'attention', native: () => Promise<void>) {
  const jobs = snapshot.filter(job => action !== 'attention' || job.status === 'failed');
  await Promise.all([native(), ...jobs.map(job =>
    spaceJobAction(job.id, action === 'attention' ? 'remove' : action, async () => {}))]);
}
