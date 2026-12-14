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
