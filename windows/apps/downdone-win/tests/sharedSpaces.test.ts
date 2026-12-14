import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { availabilityBadgeMeta, sortAndFilterSpaceItems } from '../src/utils/sharedSpaces.ts';
import type { SharedSpaceAvailability, SharedSpaceItemDto } from '../src/types/ipc.ts';

interface FixtureFile {
  members: Array<{ device_id: string; display_name: string }>;
  items: Array<{
    item_id: string;
    space_id: string;
    kind: 'file' | 'folder' | 'note' | 'link' | 'reference';
    author_device_id: string;
    parent_folder_id: string | null;
    title: string;
    note_text: string | null;
    link_url: string | null;
    file: {
      display_name: string;
      relative_path: string;
      size_bytes: number;
      mime_type: string;
      content_version: string;
      availability: SharedSpaceAvailability;
    } | null;
    revision: number;
    updated_at_ms: number;
    deleted: boolean;
  }>;
  expected_name_asc_ids: string[];
  expected_size_desc_ids: string[];
  all_availabilities: SharedSpaceAvailability[];
}

const here = path.dirname(fileURLToPath(import.meta.url));
const fixturePath = path.resolve(here, '../../../../fixtures/stage7/ui-sorting-cases.json');
const fixture = JSON.parse(fs.readFileSync(fixturePath, 'utf8')) as FixtureFile;

const membersById = new Map(fixture.members.map((m) => [m.device_id, m.display_name]));
const dtoItems: SharedSpaceItemDto[] = fixture.items
  .filter((i) => !i.deleted)
  .map((i) => ({
    itemId: i.item_id,
    spaceId: i.space_id,
    kind: i.kind,
    authorDeviceId: i.author_device_id,
    ownerDisplayName: membersById.get(i.author_device_id) ?? i.author_device_id,
    parentFolderId: i.parent_folder_id,
    title: i.title,
    noteText: i.note_text,
    linkUrl: i.link_url,
    fileDisplayName: i.file?.display_name ?? null,
    fileRelativePath: i.file?.relative_path ?? null,
    sizeBytes: i.file?.size_bytes ?? null,
    mimeType: i.file?.mime_type ?? null,
    contentVersion: i.file?.content_version ?? null,
    availability: i.file?.availability ?? 'available',
    boardX: null,
    boardY: null,
    boardWidth: null,
    boardHeight: null,
    boardZIndex: null,
    revision: i.revision,
    updatedAtMs: i.updated_at_ms,
  }));

test('sharedSpaces UI sorting matches cross-platform fixture for folders first + name asc and size desc', () => {
  const byName = sortAndFilterSpaceItems(dtoItems, null, '', 'name', true);
  assert.deepEqual(
    byName.map((i) => i.itemId),
    fixture.expected_name_asc_ids,
  );

  const bySizeDesc = sortAndFilterSpaceItems(dtoItems, null, '', 'size', false);
  assert.deepEqual(
    bySizeDesc.map((i) => i.itemId),
    fixture.expected_size_desc_ids,
  );
});

test('sharedSpaces UI filtering handles Cyrillic query without losing owner info', () => {
  const hits = sortAndFilterSpaceItems(dtoItems, null, 'Сцена', 'name', true);
  assert.equal(hits.length, 1);
  assert.equal(hits[0].itemId, 'itm-big-file');
  assert.equal(hits[0].ownerDisplayName, 'Борис · ПК');
});

test('sharedSpaces availability metadata distinguishes all 8 states with relink only for moved/disconnected', () => {
  const labels = new Set<string>();
  for (const st of fixture.all_availabilities) {
    const meta = availabilityBadgeMeta(st);
    labels.add(meta.labelKey);
    assert.equal(meta.canRelink, st === 'file_moved' || st === 'volume_disconnected');
    assert.equal(meta.canDownload, st === 'available');
  }
  assert.equal(labels.size, 8);
});
