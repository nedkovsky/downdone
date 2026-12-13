import type { ArchiveEntryDto } from '../types/ipc';

export type ArchiveSortField = 'name' | 'size' | 'compressedSize' | 'type' | 'modified';

export const ARCHIVE_ENCODINGS: { value: string; label: string }[] = [
  { value: 'auto', label: 'Automatic' },
  { value: 'utf8', label: 'UTF-8' },
  { value: 'cp866', label: 'CP866 (DOS Cyrillic)' },
  { value: 'cp1251', label: 'Windows-1251' },
  { value: 'cp437', label: 'CP437 (DOS Latin)' },
  { value: 'shiftJIS', label: 'Shift-JIS' },
  { value: 'latin1', label: 'ISO-8859-1' },
];

export function isZipArchiveName(name: string, isDirectory: boolean): boolean {
  return !isDirectory && name.toLocaleLowerCase().endsWith('.zip');
}

export function archiveEntryTypeLabel(entry: ArchiveEntryDto): string {
  if (entry.isDirectory) return 'Folder';
  const dot = entry.name.lastIndexOf('.');
  if (dot > 0 && dot < entry.name.length - 1) {
    return entry.name.slice(dot + 1).toUpperCase();
  }
  return 'File';
}

export function sortArchiveEntries(
  entries: ArchiveEntryDto[],
  field: ArchiveSortField,
  ascending: boolean,
): ArchiveEntryDto[] {
  const copy = [...entries];
  copy.sort((a, b) => {
    if (a.isDirectory !== b.isDirectory) {
      return a.isDirectory ? -1 : 1;
    }
    let cmp = 0;
    switch (field) {
      case 'name':
        cmp = a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: 'base' });
        break;
      case 'size':
        cmp = a.uncompressedSize - b.uncompressedSize;
        break;
      case 'compressedSize':
        cmp = a.compressedSize - b.compressedSize;
        break;
      case 'type':
        cmp = archiveEntryTypeLabel(a).localeCompare(archiveEntryTypeLabel(b));
        break;
      case 'modified': {
        const ta = a.modifiedAt ? Date.parse(a.modifiedAt) : 0;
        const tb = b.modifiedAt ? Date.parse(b.modifiedAt) : 0;
        cmp = ta - tb;
        break;
      }
    }
    if (cmp === 0) {
      cmp = a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: 'base' });
    }
    return ascending ? cmp : -cmp;
  });
  return copy;
}
