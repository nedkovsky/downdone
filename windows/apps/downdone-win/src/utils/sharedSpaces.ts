import type {
  SharedSpaceAvailability,
  SharedSpaceItemDto,
  SharedSpaceSortOrder,
} from '../types/ipc';

export interface AvailabilityBadgeMeta {
  availability: SharedSpaceAvailability;
  labelKey: string;
  tone: 'ok' | 'muted' | 'warn' | 'danger';
  canRelink: boolean;
  canDownload: boolean;
}

const AVAILABILITY_META: Record<SharedSpaceAvailability, AvailabilityBadgeMeta> = {
  available: {
    availability: 'available',
    labelKey: 'Available',
    tone: 'ok',
    canRelink: false,
    canDownload: true,
  },
  owner_offline: {
    availability: 'owner_offline',
    labelKey: 'Owner offline',
    tone: 'muted',
    canRelink: false,
    canDownload: false,
  },
  organizer_offline: {
    availability: 'organizer_offline',
    labelKey: 'Organizer offline',
    tone: 'muted',
    canRelink: false,
    canDownload: false,
  },
  volume_disconnected: {
    availability: 'volume_disconnected',
    labelKey: 'Connect drive',
    tone: 'warn',
    canRelink: true,
    canDownload: false,
  },
  file_moved: {
    availability: 'file_moved',
    labelKey: 'File moved',
    tone: 'warn',
    canRelink: true,
    canDownload: false,
  },
  version_changed: {
    availability: 'version_changed',
    labelKey: 'Version changed',
    tone: 'warn',
    canRelink: false,
    canDownload: false,
  },
  access_denied: {
    availability: 'access_denied',
    labelKey: 'Access denied',
    tone: 'danger',
    canRelink: false,
    canDownload: false,
  },
  unpublished: {
    availability: 'unpublished',
    labelKey: 'Unpublished',
    tone: 'danger',
    canRelink: false,
    canDownload: false,
  },
};

export function availabilityBadgeMeta(
  availability: SharedSpaceAvailability,
): AvailabilityBadgeMeta {
  return AVAILABILITY_META[availability] ?? AVAILABILITY_META.access_denied;
}

export function sortAndFilterSpaceItems(
  items: SharedSpaceItemDto[],
  parentFolderId: string | null,
  searchQuery = '',
  sortOrder: SharedSpaceSortOrder = 'name',
  ascending = true,
): SharedSpaceItemDto[] {
  const query = searchQuery.trim().toLowerCase();
  const filtered = items.filter((item) => {
    if (item.parentFolderId !== parentFolderId) return false;
    if (!query) return true;
    if (item.title.toLowerCase().includes(query)) return true;
    if (item.fileDisplayName && item.fileDisplayName.toLowerCase().includes(query)) return true;
    if (item.ownerDisplayName.toLowerCase().includes(query)) return true;
    return false;
  });

  return [...filtered].sort((a, b) => {
    const aFolder = a.kind === 'folder';
    const bFolder = b.kind === 'folder';
    if (aFolder !== bFolder) {
      return aFolder ? -1 : 1;
    }

    let cmp = 0;
    if (sortOrder === 'name') {
      cmp = compareLower(a.title, b.title);
    } else if (sortOrder === 'size') {
      const sa = a.sizeBytes ?? 0;
      const sb = b.sizeBytes ?? 0;
      cmp = sa < sb ? -1 : sa > sb ? 1 : 0;
    } else if (sortOrder === 'updated_at') {
      cmp = a.updatedAtMs < b.updatedAtMs ? -1 : a.updatedAtMs > b.updatedAtMs ? 1 : 0;
    } else {
      cmp = compareLower(a.ownerDisplayName, b.ownerDisplayName);
    }

    if (cmp !== 0) {
      return ascending ? cmp : -cmp;
    }

    const titleTie = compareLower(a.title, b.title);
    if (titleTie !== 0) return titleTie;
    return a.itemId < b.itemId ? -1 : a.itemId > b.itemId ? 1 : 0;
  });
}

function compareLower(a: string, b: string): number {
  const la = a.toLowerCase();
  const lb = b.toLowerCase();
  return la < lb ? -1 : la > lb ? 1 : 0;
}

export const ORGANIZER_DEPENDENCY_NOTICE =
  "The organizer's device stores the authoritative catalog and approves new participants. When offline, snapshots stay readable, while changes and new transfers are paused.";

export interface BoardBounds {
  minX: number;
  minY: number;
  maxX: number;
  maxY: number;
}

export interface BoardViewportFit {
  zoom: number;
  panX: number;
  panY: number;
}

export function clampBoardZoom(zoom: number): number {
  if (!Number.isFinite(zoom)) return 1;
  return Math.max(0.25, Math.min(2.5, zoom));
}

export function isSafeSpaceLinkUrl(raw: string): boolean {
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > 2048) return false;
  try {
    const parsed = new URL(trimmed);
    return (parsed.protocol === 'http:' || parsed.protocol === 'https:') && parsed.hostname.length > 0;
  } catch {
    return false;
  }
}

export function defaultBoardPosition(index: number): {
  x: number;
  y: number;
  width: number;
  height: number;
  zIndex: number;
} {
  const col = index % 4;
  const row = Math.floor(index / 4);
  return {
    x: 40 + col * 260,
    y: 40 + row * 190,
    width: 240,
    height: 160,
    zIndex: index + 1,
  };
}

export function computeBoardBounds(items: SharedSpaceItemDto[]): BoardBounds | null {
  if (items.length === 0) return null;
  let minX = Number.POSITIVE_INFINITY;
  let minY = Number.POSITIVE_INFINITY;
  let maxX = Number.NEGATIVE_INFINITY;
  let maxY = Number.NEGATIVE_INFINITY;
  items.forEach((item, idx) => {
    const fallback = defaultBoardPosition(idx);
    const x = item.boardX ?? fallback.x;
    const y = item.boardY ?? fallback.y;
    const w = item.boardWidth ?? fallback.width;
    const h = item.boardHeight ?? fallback.height;
    minX = Math.min(minX, x);
    minY = Math.min(minY, y);
    maxX = Math.max(maxX, x + w);
    maxY = Math.max(maxY, y + h);
  });
  return { minX, minY, maxX, maxY };
}

export function computeShowAllViewport(
  items: SharedSpaceItemDto[],
  viewportWidth: number,
  viewportHeight: number,
): BoardViewportFit {
  const bounds = computeBoardBounds(items);
  if (!bounds) {
    return { zoom: 1, panX: 0, panY: 0 };
  }
  const padding = 24;
  const cw = Math.max(120, bounds.maxX - bounds.minX);
  const ch = Math.max(120, bounds.maxY - bounds.minY);
  const rawZoom = Math.min(
    (viewportWidth - padding * 2) / cw,
    (viewportHeight - padding * 2) / ch,
  );
  const zoom = clampBoardZoom(Math.min(1.5, Math.max(0.35, rawZoom)));
  return {
    zoom,
    panX: padding - bounds.minX * zoom,
    panY: padding - bounds.minY * zoom,
  };
}

/** Feed the returned URL to usePhonePairingCode. A local document alone is
 * insufficient: the host must have received its signaling-ready event. */
export function hostedSpaceQRPayload(event: { type: string; inviteUrl?: string } | null): string | null {
  if (event?.type !== 'ready' || !event.inviteUrl) return null;
  const url = event.inviteUrl;
  // A 32-byte fragment encodes to 43 characters, with two unused final bits.
  return /^https:\/\/(?:dd|downdone)\.denbych\.com\/space\/[\w-]{8,128}\?i=[\w-]{4,128}#[\w-]{42}[AEIMQUYcgkosw048]$/.test(url)
    ? url : null;
}
