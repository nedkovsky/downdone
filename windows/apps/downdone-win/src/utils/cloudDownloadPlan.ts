import type { StorageItemDto } from '../types/ipc';

export interface CloudPlanEntry {
  item: StorageItemDto;
  parts: string[];
  relativePath: string;
  isLeaf: boolean;
}

function loadFolder<T>(load: Promise<T>, signal: AbortSignal): Promise<T> {
  return new Promise((resolve, reject) => {
    const abort = () => reject(signal.reason);
    signal.addEventListener('abort', abort, { once: true });
    if (signal.aborted) abort();
    load.then(resolve, reject).finally(() => signal.removeEventListener('abort', abort));
  });
}

export async function scanCloudDownloadPlan(
  roots: StorageItemDto[],
  list: (path: string) => Promise<StorageItemDto[]>,
  signal: AbortSignal,
): Promise<CloudPlanEntry[]> {
  const entries: CloudPlanEntry[] = [];
  const pending = roots.map((item) => ({ item, parent: [] as string[] })).reverse();
  const seen = new Set<string>();
  const scanSignal = AbortSignal.any([signal, AbortSignal.timeout(90_000)]);
  while (pending.length) {
    scanSignal.throwIfAborted();
    const { item, parent } = pending.pop()!;
    const parts = [...parent, item.name];
    const relativePath = parts.join('/');
    const key = relativePath.normalize('NFC').toLowerCase();
    if (entries.length + pending.length >= 5_000
        || parts.length > 32 || !item.name || ['.', '..'].includes(item.name)
        || /[\\/:*?"<>|\x00-\x1f\x7f]/.test(item.name)
        || /[ .]$/.test(item.name)
        || /^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:[ .]|$)/i.test(item.name)
        || seen.has(key)) {
      throw new Error('invalid-plan');
    }
    seen.add(key);
    const children = item.isDirectory ? await loadFolder(list(item.remotePath), scanSignal) : [];
    scanSignal.throwIfAborted();
    if (entries.length + pending.length + children.length >= 5_000
        || children.some((child) => child.remotePath !== [item.remotePath, child.name].filter(Boolean).join('/'))) {
      throw new Error('invalid-plan');
    }
    entries.push({ item, parts, relativePath, isLeaf: children.length === 0 });
    pending.push(...children.map((child) => ({ item: child, parent: parts })).reverse());
  }
  return entries;
}

export function excludedFromCloudPlan(entry: CloudPlanEntry, excluded: Set<string>, parentOnly = false) {
  return entry.parts.slice(0, parentOnly ? -1 : undefined)
    .some((_, index) => excluded.has(entry.parts.slice(0, index + 1).join('/')));
}

export function selectedCloudPlanEntries(entries: CloudPlanEntry[], excluded: Set<string>) {
  return entries.filter((entry) => entry.isLeaf && !excludedFromCloudPlan(entry, excluded));
}

export function cloudPlanFits(required: number | null, available: number | null): boolean {
  return required !== null && available !== null && required <= available;
}

export function cloudPlanBytes(entries: CloudPlanEntry[]): number | null {
  let total = 0;
  for (const { item } of entries) {
    if (item.isDirectory) continue;
    if (item.sizeBytes == null || !Number.isSafeInteger(item.sizeBytes) || item.sizeBytes < 0) return null;
    total += item.sizeBytes;
    if (!Number.isSafeInteger(total)) return null;
  }
  return total;
}
