import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { canvasBounds, createSpaceCanvasCommands, fitCanvas } from '../public/assets/space-canvas-commands.js';

let catalog = { revision: '9007199254740993', items: [
  { item_id: 'a', board_x: 10, board_y: 20, board_width: 100, board_height: 50 },
  { item_id: 'gone', deleted: true, board_x: -500, board_y: -500, board_width: 10, board_height: 10 },
], zones: [{ zone_id: 'z', board_x: -20, board_y: 0, board_width: 40, board_height: 30 }] };
assert.deepEqual(canvasBounds(catalog), { x: -20, y: 0, width: 130, height: 70, empty: false });
const fit = fitCanvas(catalog, { width: 400, height: 300 });
assert.equal(fit.scale, Math.min(336 / 130, 236 / 70));
assert.deepEqual(fitCanvas({ items: [], zones: [] }, { width: 200, height: 100 }),
  { x: 0, y: 0, scale: 1, bounds: { x: 0, y: 0, width: 0, height: 0, empty: true } });

const committed = [], fileObjects = [], snapshots = [];
const fixture = JSON.parse(readFileSync(new URL('../../../fixtures/stage7/canvas-commands.json', import.meta.url), 'utf8'));
let nextId = 0;
const commands = createSpaceCanvasCommands({ getCatalog: () => catalog,
  storage: { async registerFile(file) { fileObjects.push(file); return `managed-${file.name}`; }, async storeSnapshot(blob) { snapshots.push(blob); return 'snapshot-1'; }, async releaseFile(ref) { released.push(ref); } },
  commit: async command => { committed.push(command); }, id: () => `id-${++nextId}` });

const file = new Blob(['source'], { type: 'text/plain' });
const released = [];
file.name = 'source.txt';
const inserted = await commands.insertFile(file, { x: 5, y: 7 });
assert.equal(inserted.kind, 'file');
assert.equal(inserted.file_ref, 'managed-source.txt');
assert.equal(fileObjects[0], file, 'original file is passed by reference to the explicit storage adapter');
const dropped = await commands.dropFiles([file, file, file], fixture.point);
assert.equal(dropped.length, 3);
assert.equal(dropped[0].board_width, 240);
assert.equal(dropped[0].board_height, 160);
assert.equal(commands.dropImage, commands.pasteImage);
assert.deepEqual(dropped.map(row => ({ x: row.board_x, y: row.board_y })), fixture.batch);
assert.equal(committed.length, 4);

const note = await commands.insertText('hello', { x: 1, y: 2 });
assert.equal(note.kind, 'note');
assert.equal(note.text, 'hello');
const link = await commands.insertUrl('https://example.org/path', { x: 3, y: 4 });
assert.equal(link.url, 'https://example.org/path');
await assert.rejects(commands.insertUrl('javascript:alert(1)', { x: 0, y: 0 }), /HTTP\(S\)/);
const image = new Blob(['png'], { type: 'image/png' });
await commands.insertImage(image, { x: 8, y: 9 });
assert.equal(snapshots[0], image);

const arranged = await commands.arrange();
assert.equal(arranged.action, 'arrange');
assert.equal(arranged.base_catalog_revision, '9007199254740993');
assert.equal(canvasBounds({items: [{ item_id: 'legacy' }]}).empty, true);
assert.equal(arranged.placements.length, 2, 'deleted objects are excluded');
assert.equal(committed.at(-1), arranged, 'arrangement is one explicit commit');
const fixtureCatalog = { revision: '1', items: fixture.objects.filter(row => row.kind === 'item').map(row => ({ item_id: row.id, board_x: row.x, board_y: row.y,
  board_width: row.width, board_height: row.height, board_z_index: row.z_index })),
  zones: fixture.objects.filter(row => row.kind === 'zone').map(row => ({ zone_id: row.id, board_x: row.x, board_y: row.y,
    board_width: row.width, board_height: row.height, board_z_index: row.z_index })) };
assert.deepEqual(canvasBounds(fixtureCatalog), { ...fixture.bounds, empty: false });
const fixtureArrange = createSpaceCanvasCommands({ getCatalog: () => fixtureCatalog, storage: { registerFile() {}, storeSnapshot() {} }, commit() {} });
const fixturePlan = await fixtureArrange.arrange();
assert.deepEqual(fixturePlan.placements.map(row => ({ kind: row.item_id ? 'item' : 'zone', id: row.item_id ?? row.zone_id, x: row.x, y: row.y })), fixture.arranged);
const failCommands = createSpaceCanvasCommands({ getCatalog: () => catalog,
  storage: { registerFile() {}, async storeSnapshot() { return 'snapshot-failed-commit'; }, async releaseFile(ref) { released.push(ref); } },
  async commit() { throw new Error('commit failed'); } });
await assert.rejects(failCommands.insertImage(image, { x: 0, y: 0 }), /commit failed/);
assert.equal(released.at(-1), 'snapshot-failed-commit');
const storageCalls = snapshots.length;
await assert.rejects(commands.pasteImage(image, { x: Number.NaN, y: 0 }), /point/);
assert.equal(snapshots.length, storageCalls, 'invalid point is rejected before snapshot storage');
await assert.rejects(commands.insertText('   ', { x: 0, y: 0 }), /Invalid text/);
assert.throws(() => commands.fit({ width: 0, height: 10 }), /viewport/);
assert.throws(() => createSpaceCanvasCommands({}), /adapters/);
const switching = createSpaceCanvasCommands({ getCatalog: () => catalog, storage: {
  async registerFile() { catalog = { items: [], zones: [] }; return 'stale'; },
  async storeSnapshot() {}, releaseFile(ref) { released.push(ref); }
}, commit() { assert.fail('File must not enter a different space'); } });
await assert.rejects(switching.insertFile(file, fixture.point), /changed/);
assert.equal(released.at(-1), 'stale');
catalog = undefined;
await assert.rejects(commands.insertText('x', { x: 0, y: 0 }), /unavailable/);
console.log('PASS  S5 explicit insertion, managed-storage adapter, Fit, and Arrange commands');
