// UI-independent commands for explicit canvas insertion, fitting, and arrangement.
// Callers provide storage and commit adapters. This module performs no browser I/O.
const MAX_TEXT_BYTES = 64 * 1024;
const MAX_FILES = 100;
const encoder = new TextEncoder();

function point(value) {
  if (!value || !Number.isFinite(value.x) || !Number.isFinite(value.y)) throw new TypeError('Invalid canvas point');
  return { x: value.x, y: value.y };
}
function size(value, fallback = { width: 240, height: 160 }) {
  const width = value?.width ?? fallback.width;
  const height = value?.height ?? fallback.height;
  if (!Number.isFinite(width) || width <= 0 || !Number.isFinite(height) || height <= 0) throw new TypeError('Invalid canvas size');
  return { width, height };
}
function active(row) { return row && !row.deleted; }
function positioned(row) {
  return active(row) && [row.board_x, row.board_y, row.board_width, row.board_height].every(Number.isFinite)
    && row.board_width > 0 && row.board_height > 0;
}
function compareUtf8(a, b) {
  const left = encoder.encode(a), right = encoder.encode(b);
  for (let i = 0; i < Math.min(left.length, right.length); i++) if (left[i] !== right[i]) return left[i] - right[i];
  return left.length - right.length;
}

export function canvasBounds(catalog) {
  // Catalog coordinates are already world-space, including zone children.
  const entries = [...(catalog?.zones ?? []), ...(catalog?.items ?? [])].filter(positioned);
  if (!entries.length) return { x: 0, y: 0, width: 0, height: 0, empty: true };
  const left = Math.min(...entries.map(row => row.board_x));
  const top = Math.min(...entries.map(row => row.board_y));
  const right = Math.max(...entries.map(row => row.board_x + row.board_width));
  const bottom = Math.max(...entries.map(row => row.board_y + row.board_height));
  if (![left, top, right, bottom].every(Number.isFinite)) throw new TypeError('Invalid canvas geometry');
  return { x: left, y: top, width: right - left, height: bottom - top, empty: false };
}

export function fitCanvas(catalog, viewport, padding = 32) {
  const width = viewport?.width, height = viewport?.height;
  if (!Number.isFinite(width) || width <= 0 || !Number.isFinite(height) || height <= 0 || !Number.isFinite(padding) || padding < 0) {
    throw new TypeError('Invalid viewport');
  }
  const bounds = canvasBounds(catalog);
  if (bounds.empty) return { x: 0, y: 0, scale: 1, bounds };
  const availableWidth = Math.max(1, width - padding * 2);
  const availableHeight = Math.max(1, height - padding * 2);
  const scale = Math.min(availableWidth / bounds.width, availableHeight / bounds.height);
  return { x: (width - bounds.width * scale) / 2 - bounds.x * scale,
    y: (height - bounds.height * scale) / 2 - bounds.y * scale, scale, bounds };
}

export function createSpaceCanvasCommands({ getCatalog, storage, commit, id = () => crypto.randomUUID() }) {
  if (typeof getCatalog !== 'function' || typeof commit !== 'function' || !storage || typeof storage.storeSnapshot !== 'function' || typeof storage.registerFile !== 'function') {
    throw new TypeError('Canvas command adapters are required');
  }
  async function add(kind, payload, at, dimensions) {
    const catalog = getCatalog();
    if (!catalog) throw new Error('Canvas is unavailable');
    const origin = point(at);
    const frame = size(dimensions);
    const command = { action: 'create_item', item_id: id(), kind, board_x: origin.x, board_y: origin.y,
      board_width: frame.width, board_height: frame.height, ...payload };
    await commit(command);
    return command;
  }
  async function addStoredFile(register, title, at, extra = {}) {
    const catalog = getCatalog();
    if (!catalog) throw new Error('Canvas is unavailable');
    const fileRef = await register();
    try {
      if (getCatalog() !== catalog) throw new Error('Canvas changed during import');
      return await add('file', { title, file_ref: fileRef, ...extra }, at);
    } catch (error) {
      await storage.releaseFile?.(fileRef);
      throw error;
    }
  }
  async function insertFiles(files, at) {
    const rows = Array.from(files ?? []);
    if (!rows.length || rows.length > MAX_FILES) throw new TypeError('Select between 1 and 100 files');
    const origin = point(at);
    const destination = getCatalog();
    const result = [];
    for (let index = 0; index < rows.length; index++) {
      const current = getCatalog();
      if (!current || (current !== destination && (!destination?.space_id || current.space_id !== destination.space_id))) {
        throw new Error('Canvas changed during import');
      }
      const file = rows[index];
      if (!file || typeof file.name !== 'string' || typeof file.size !== 'number' || !Number.isFinite(file.size) || file.size < 0) throw new TypeError('Invalid file');
      result.push(await addStoredFile(() => storage.registerFile(file), file.name, { x: origin.x + index * 24, y: origin.y + index * 24 }));
    }
    return result;
  }
  async function insertText(text, at) {
    if (typeof text !== 'string' || !text.trim() || encoder.encode(text).byteLength > MAX_TEXT_BYTES) throw new TypeError('Invalid text');
    return add('note', { title: Array.from(text.trim()).slice(0, 120).join(''), text }, at);
  }
  async function insertUrl(raw, at) {
    let url;
    try { url = new URL(raw); } catch { throw new TypeError('Invalid URL'); }
    if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) throw new TypeError('Only public HTTP(S) URLs are supported');
    return add('link', { title: url.hostname, url: url.href }, at);
  }
  async function insertImage(blob, at) {
    if (!(blob instanceof Blob) || !blob.size || !blob.type.startsWith('image/')) throw new TypeError('Select an image');
    return addStoredFile(() => storage.storeSnapshot(blob), 'Image', point(at), { media_type: blob.type, is_snapshot: true });
  }
  return Object.freeze({
    insertFile(file, at) { return insertFiles([file], at).then(rows => rows[0]); },
    insertFiles,
    pasteFiles(files, at) { return insertFiles(files, at); },
    dropFiles(files, at) { return insertFiles(files, at); },
    insertText, pasteText: insertText, dropText: insertText,
    insertUrl, pasteUrl: insertUrl, dropUrl: insertUrl,
    insertImage, pasteImage: insertImage, dropImage: insertImage,
    fit(viewport, padding) { return fitCanvas(getCatalog(), viewport, padding); },
    async arrange() {
      const catalog = getCatalog();
      if (!catalog) throw new Error('Canvas is unavailable');
      if (typeof catalog.revision !== 'string' || !/^(0|[1-9][0-9]{0,19})$/.test(catalog.revision) ||
          BigInt(catalog.revision) > 18446744073709551615n) throw new TypeError('Invalid catalog revision');
      const gap = 24, columns = 4;
      const rows = [
        ...(catalog.items ?? []).filter(row => positioned(row) && row.zone_id == null).map(row => ({ kind: 'item', id: row.item_id, row })),
        ...(catalog.zones ?? []).filter(positioned).map(row => ({ kind: 'zone', id: row.zone_id, row })),
      ].sort((a, b) => (a.row.board_z_index ?? a.row.z_index ?? 0) - (b.row.board_z_index ?? b.row.z_index ?? 0) ||
        compareUtf8(a.id, b.id) || (a.kind === b.kind ? 0 : a.kind === 'item' ? -1 : 1));
      const cellWidth = rows.length ? Math.max(...rows.map(({ row }) => row.board_width)) : 0;
      const cellHeight = rows.length ? Math.max(...rows.map(({ row }) => row.board_height)) : 0;
      const placements = rows.map(({ kind, id, row }, index) => ({
        ...(kind === 'item' ? { item_id: id } : { zone_id: id }),
        x: 40 + (index % columns) * (cellWidth + gap), y: 40 + Math.floor(index / columns) * (cellHeight + gap),
      }));
      const command = { action: 'arrange', base_catalog_revision: catalog.revision, placements };
      await commit(command);
      return command;
    },
  });
}
