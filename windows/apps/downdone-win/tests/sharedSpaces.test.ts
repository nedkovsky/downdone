import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  availabilityBadgeMeta,
  hostedSpaceQRPayload,
  computeBoardBounds,
  computeShowAllViewport,
  isSafeSpaceLinkUrl,
  sortAndFilterSpaceItems,
} from '../src/utils/sharedSpaces.ts';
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

test('sharedSpaces board bounds, Show All fit, and safe http/https link policy match Stage 7.6 fixture', () => {
  const boardFixturePath = path.resolve(
    here,
    '../../../../fixtures/stage7/board-and-web-cases.json',
  );
  const boardCases = JSON.parse(fs.readFileSync(boardFixturePath, 'utf8')) as {
    space_id: string;
    board_cards: Array<{
      item_id: string;
      kind: 'file' | 'folder' | 'note' | 'link';
      title: string;
      note_text: string | null;
      link_url: string | null;
      author_device_id: string;
      board_x: number;
      board_y: number;
      board_width: number;
      board_height: number;
      board_z_index: number;
    }>;
    expected_bounds: { min_x: number; min_y: number; max_x: number; max_y: number };
    safe_links: string[];
    unsafe_links: string[];
  };

  const mapped: SharedSpaceItemDto[] = boardCases.board_cards.map((c) => ({
    itemId: c.item_id,
    spaceId: boardCases.space_id,
    kind: c.kind,
    authorDeviceId: c.author_device_id,
    ownerDisplayName: c.author_device_id,
    parentFolderId: null,
    title: c.title,
    noteText: c.note_text,
    linkUrl: c.link_url,
    fileDisplayName: null,
    fileRelativePath: null,
    sizeBytes: null,
    mimeType: null,
    contentVersion: null,
    availability: 'available',
    boardX: c.board_x,
    boardY: c.board_y,
    boardWidth: c.board_width,
    boardHeight: c.board_height,
    boardZIndex: c.board_z_index,
    revision: 1,
    updatedAtMs: 1_700_000_000_000,
  }));

  const bounds = computeBoardBounds(mapped);
  assert.deepEqual(bounds, {
    minX: boardCases.expected_bounds.min_x,
    minY: boardCases.expected_bounds.min_y,
    maxX: boardCases.expected_bounds.max_x,
    maxY: boardCases.expected_bounds.max_y,
  });

  const fit = computeShowAllViewport(mapped, 800, 480);
  assert.ok(fit.zoom >= 0.35 && fit.zoom <= 1.5);

  for (const okUrl of boardCases.safe_links) {
    assert.equal(isSafeSpaceLinkUrl(okUrl), true, `expected safe link ${okUrl}`);
  }
  for (const badUrl of boardCases.unsafe_links) {
    assert.equal(isSafeSpaceLinkUrl(badUrl), false, `expected unsafe link rejected ${badUrl}`);
  }
});

test('space QR contains only a ready hosted URL, never the separate PIN or a query secret', () => {
  const inviteUrl = 'https://dd.denbych.com/space/space-123?i=inv1#' + 'A'.repeat(43);
  const ready = { type: 'ready', inviteUrl, pin: '0192' };
  assert.equal(hostedSpaceQRPayload(ready), inviteUrl);
  assert.equal(hostedSpaceQRPayload({ ...ready, type: 'ended' }), null);
  assert.equal(hostedSpaceQRPayload({ ...ready, inviteUrl: inviteUrl.replace('?i=', '?pin=0192&i=') }), null);
  assert.equal(hostedSpaceQRPayload({ ...ready, inviteUrl: inviteUrl.replace('dd.denbych.com', 'example.org') }), null);
  assert.equal(hostedSpaceQRPayload({ ...ready, inviteUrl: inviteUrl.slice(0, -1) + 'B' }), null);
});
