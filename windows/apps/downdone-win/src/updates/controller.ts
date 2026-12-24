import type { DownloadEvent } from '@tauri-apps/plugin-updater';

export interface UpdateHandle {
  version: string;
  body?: string;
  download(onEvent?: (event: DownloadEvent) => void, options?: { timeout: number }): Promise<void>;
  install(options: { restartAfterInstall: boolean }): Promise<void>;
  close(): Promise<void>;
}
export interface UpdateState {
  phase: 'idle' | 'checking' | 'current' | 'available' | 'downloading' | 'ready' | 'installing' | 'error';
  currentVersion: string;
  availableVersion?: string;
  notes?: string;
  downloaded: number;
  total?: number;
  error?: 'check' | 'download' | 'install' | 'busy';
}
export const initialUpdateState: UpdateState = { phase: 'idle', currentVersion: '', downloaded: 0 };

function publicVersion(version: string): string {
  return version.replace(/^(\d+\.\d+)\.0$/, '$1');
}

// Installs are always explicit. A completed HTTP download is not trusted until the
// native updater has resolved download(), including signature/version verification.
export class UpdateController {
  private state: UpdateState = { ...initialUpdateState };
  private handle: UpdateHandle | null = null;
  private verified = false;
  private operating = false;
  private disposed = false;
  private checkUpdate: () => Promise<UpdateHandle | null>;
  private hasActiveWork: () => Promise<boolean>;
  private changed: (state: UpdateState) => void;
  private now: () => number;
  private lastCheckAttemptAt: number | null = null;

  constructor(
    checkUpdate: () => Promise<UpdateHandle | null>,
    hasActiveWork: () => Promise<boolean>,
    changed: (state: UpdateState) => void,
    now: () => number = Date.now,
  ) {
    this.checkUpdate = checkUpdate;
    this.hasActiveWork = hasActiveWork;
    this.changed = changed;
    this.now = now;
  }
  setCurrentVersion(version: string) { this.patch({ currentVersion: publicVersion(version) }); }
  private patch(patch: Partial<UpdateState>) {
    if (this.disposed) return;
    this.state = { ...this.state, ...patch };
    this.changed(this.state);
  }
  private async close(handle: UpdateHandle | null) { await handle?.close().catch(() => {}); }

  async check(options?: { silent?: boolean }) {
    const silent = Boolean(options?.silent);
    if (this.disposed || this.operating) return;
    if (silent && this.verified) return;
    this.operating = true;
    this.lastCheckAttemptAt = this.now();
    if (!silent) {
      this.patch({ phase: 'checking', error: undefined });
    }
    try {
      const next = await this.checkUpdate();
      if (this.disposed) { await this.close(next); return; }
      await this.close(this.handle);
      this.handle = next;
      this.verified = false;
      if (next) {
        this.patch({ phase: 'available', availableVersion: publicVersion(next.version), notes: next.body, downloaded: 0, total: undefined, error: undefined });
      } else if (!(silent && this.state.phase === 'idle')) {
        this.patch({ phase: 'current', availableVersion: undefined, notes: undefined, downloaded: 0, total: undefined, error: undefined });
      }
    } catch {
      if (!silent) {
        this.patch({ phase: this.handle ? (this.verified ? 'ready' : 'available') : 'error', error: 'check' });
      }
    } finally {
      this.operating = false;
      if (this.disposed) { await this.close(this.handle); this.handle = null; }
    }
  }

  async checkIfDue(minIntervalMs: number, options?: { silent?: boolean }): Promise<boolean> {
    if (this.disposed || this.operating) return false;
    if (options?.silent && this.verified) return false;
    if (this.lastCheckAttemptAt !== null && this.now() - this.lastCheckAttemptAt < minIntervalMs) {
      return false;
    }
    await this.check(options);
    return true;
  }

  async install() {
    if (this.disposed || this.operating || !this.handle) return;
    this.operating = true;
    let stage: 'download' | 'install' = this.verified ? 'install' : 'download';
    const handle = this.handle;
    try {
      if (await this.hasActiveWork()) { this.patch({ error: 'busy' }); return; }
      if (this.disposed) return;
      if (!this.verified) {
        this.patch({ phase: 'downloading', downloaded: 0, total: undefined, error: undefined });
        await handle.download(event => {
          if (event.event === 'Started') this.patch({ downloaded: 0, total: event.data.contentLength });
          if (event.event === 'Progress') this.patch({ downloaded: this.state.downloaded + event.data.chunkLength });
        }, { timeout: 300_000 });
        this.verified = true;
      }
      if (this.disposed) return;
      this.patch({ phase: 'ready', error: undefined });
      // A transfer may have started while the installer was downloading.
      stage = 'install';
      if (await this.hasActiveWork()) { this.patch({ error: 'busy' }); return; }
      if (this.disposed) return;
      this.patch({ phase: 'installing' });
      await handle.install({ restartAfterInstall: true });
    } catch {
      this.patch({ phase: this.verified ? 'ready' : 'available', error: stage });
    } finally {
      this.operating = false;
      if (this.disposed) { await this.close(this.handle); this.handle = null; }
    }
  }
  dispose() {
    this.disposed = true;
    if (!this.operating) { void this.close(this.handle); this.handle = null; }
  }
}

// Paused/interrupted downloads and completed history must not prevent upgrades.
export function hasActiveTransfers(jobs: ReadonlyArray<{status: string}>, lan: {incoming: readonly unknown[]; transfers: ReadonlyArray<{status: string}>}, componentDownloading: boolean): boolean {
  const terminal = new Set(['completed', 'cancelled', 'failed']);
  return componentDownloading || jobs.some(job => ['queued', 'preparing', 'downloading'].includes(job.status)) || lan.incoming.length > 0 || lan.transfers.some(transfer => !terminal.has(transfer.status));
}
