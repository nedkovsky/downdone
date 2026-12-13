import assert from 'node:assert/strict';
import test from 'node:test';
import {
  buildPreviewQueue,
  computeActualPixelZoom,
  getNextPreviewIndex,
  isPreviewableName,
} from '../src/utils/preview.ts';

test('supported format detection and queue filtering', () => {
  assert.equal(isPreviewableName('photo.JPG'), true);
  assert.equal(isPreviewableName('scan.PDF'), true);
  assert.equal(isPreviewableName('raw.cr3'), true);
  assert.equal(isPreviewableName('animation.gif'), true);
  assert.equal(isPreviewableName('shot.heic'), true);
  assert.equal(isPreviewableName('doc.tiff'), true);
  assert.equal(isPreviewableName('archive.zip'), false);

  const visible = [
    { name: 'Folder', isDir: true },
    { name: 'a.jpg', isDir: false },
    { name: 'notes.txt', isDir: false },
    { name: 'b.pdf', isDir: false },
    { name: 'c.png', isDir: false },
  ];
  const queue = buildPreviewQueue(
    visible,
    (x) => x.isDir,
    (x) => x.name,
  );
  assert.deepEqual(
    queue.map((x) => x.name),
    ['a.jpg', 'b.pdf', 'c.png'],
  );
  assert.equal(getNextPreviewIndex(0, -1, queue.length), 0);
  assert.equal(getNextPreviewIndex(0, 1, queue.length), 1);
  assert.equal(getNextPreviewIndex(2, 1, queue.length), 2);
});

test('double-click toggle computes 100% pixel zoom vs fit', () => {
  const actual = computeActualPixelZoom(1.0, 4000, 3000, 1000, 800);
  assert.ok(actual > 3.5);
  assert.equal(computeActualPixelZoom(actual, 4000, 3000, 1000, 800), 1.0);
});
