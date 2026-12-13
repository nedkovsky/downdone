import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import type { ArchiveEntryDto } from '../src/types/ipc.ts';
import {
  archiveEntryTypeLabel,
  isZipArchiveName,
  sortArchiveEntries,
} from '../src/utils/archive.ts';

function makeEntry(overrides: Partial<ArchiveEntryDto>): ArchiveEntryDto {
  return {
    id: 'e:0',
    entryIndex: 0,
    path: 'file.txt',
    name: 'file.txt',
    parentPath: '',
    isDirectory: false,
    compressionMethod: 8,
    methodDisplayName: 'DEFLATE',
    compressedSize: 50,
    uncompressedSize: 100,
    modifiedAt: '2026-01-01T00:00:00Z',
    isEncrypted: false,
    isSymlink: false,
    isMethodSupported: true,
    unsupportedReason: null,
    ...overrides,
  };
}

describe('archive explorer helpers', () => {
  test('identifies .zip archives only for non-directory files', () => {
    assert.equal(isZipArchiveName('shoot.zip', false), true);
    assert.equal(isZipArchiveName('ARCHIVE.ZIP', false), true);
    assert.equal(isZipArchiveName('folder.zip', true), false);
    assert.equal(isZipArchiveName('photo.jpg', false), false);
  });

  test('sorts directories first and supports name/size/compressedSize/type sorting', () => {
    const folder = makeEntry({ id: 'd:cam', name: 'Camera A', isDirectory: true });
    const big = makeEntry({ id: 'e:1', name: 'b.raw', uncompressedSize: 5000, compressedSize: 3000 });
    const small = makeEntry({ id: 'e:2', name: 'a.jpg', uncompressedSize: 500, compressedSize: 450 });

    const byName = sortArchiveEntries([big, small, folder], 'name', true);
    assert.deepEqual(byName.map((e) => e.id), ['d:cam', 'e:2', 'e:1']);

    const bySizeDesc = sortArchiveEntries([small, folder, big], 'size', false);
    assert.deepEqual(bySizeDesc.map((e) => e.id), ['d:cam', 'e:1', 'e:2']);

    assert.equal(archiveEntryTypeLabel(folder), 'Folder');
    assert.equal(archiveEntryTypeLabel(big), 'RAW');
  });
});
