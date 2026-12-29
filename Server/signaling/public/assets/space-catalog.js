// Shared by the web guest and Windows. One instance per reliable, ordered channel.
const maxItems = 20000;
const maxBytes = 64 * 1024 * 1024;
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const uint64 = v => typeof v === 'string' && /^(0|[1-9]\d{0,19})$/.test(v) && BigInt(v) <= 18446744073709551615n;
const identifier = v => typeof v === 'string' && !!v && !/[|\x00-\x1f\x7f]/.test(v) && encoder.encode(v).length <= 128;
function title(value) {
  if (typeof value !== 'string') return false;
  const trimmed = value.trim();
  return !!trimmed && encoder.encode(trimmed).length <= 256 && !/[\x00-\x08\x0a-\x1f]/.test(trimmed);
}
const geometry = row => Number.isFinite(row.board_x) && Number.isFinite(row.board_y) &&
  Number.isFinite(row.board_width) && row.board_width > 0 &&
  Number.isFinite(row.board_height) && row.board_height > 0 && Number.isSafeInteger(row.board_z_index);

function validItem(row, generation) {
  if (!identifier(row?.item_id)) return false;
  if (generation === undefined) return true; // v1 cards can lack geometry and revision metadata.
  const positioned = ['board_x', 'board_y', 'board_width', 'board_height', 'board_z_index'].some(k => k in row);
  return !row.deleted && identifier(row.author_device_id) && title(row.title) &&
    ['file', 'folder', 'note', 'link', 'reference'].includes(row.kind) &&
    uint64(row.item_revision) && row.access_generation === generation &&
    (!positioned || geometry(row)) && (row.zone_id == null || (positioned && identifier(row.zone_id)));
}

function invalid() { throw new Error('Invalid catalog page'); }

export function createCatalogReader(send, publish, spaceId, maxFrameBytes = 65536) {
  let current, latest, version;
  let expected = 0, bytes = 0, restarts = 0;
  let committed = -1n, wanted = -1n, generationFloor = -1n;
  let transfer = false, direct = false;
  let awaiting = false, draftZoneCommands = false, draftCursors = false, draftDrag = false, draftZoneDrag = false, draftFileStatus = false;
  const items = new Set(), zones = new Set();

  function request() {
    awaiting = true;
    send(encoder.encode(JSON.stringify({
      type: 'SPACE_SYNC_REQUEST', catalog_version: 2,
      ...(current && { revision: current.revision, offset: expected, access_generation: current.access_generation }),
    })));
  }

  function resetDraft() {
    current = undefined;
    expected = 0;
    draftZoneCommands = false;
    draftCursors = false;
    draftDrag = false;
    draftZoneDrag = false;
    draftFileStatus = false;
    items.clear();
    zones.clear();
  }

  function restart() {
    if (++restarts > 3) invalid();
    resetDraft();
    request();
  }

  function applyZoneDelta(page, revision) {
    const delta = page.zone_delta;
    if (awaiting || !latest || version !== 2 || latest.catalog_version !== 2 ||
        latest.access_generation === undefined || page.replacement !== undefined ||
        delta === null || typeof delta !== 'object' || Array.isArray(delta) ||
        page.base !== String(committed) || revision !== committed + 1n) return false;
    if (delta.version !== 1 || delta.kind !== 'move_zone' ||
        delta.access_generation !== latest.access_generation || !identifier(delta.zone_id) ||
        !uint64(delta.base_zone_revision) || !uint64(delta.zone_revision) ||
        delta.base_zone_revision === '0' || delta.zone_revision === '0' ||
        BigInt(delta.zone_revision) !== BigInt(delta.base_zone_revision) + 1n ||
        !Array.isArray(delta.items)) return false;
    const zoneIndex = latest.zones.findIndex(z => z.zone_id === delta.zone_id);
    if (zoneIndex < 0) return false;
    const zone = latest.zones[zoneIndex];
    if (zone.revision !== delta.base_zone_revision) return false;
    if (!Number.isFinite(delta.board_x) || !Number.isFinite(delta.board_y)) return false;
    const nextZone = { ...zone, revision: delta.zone_revision, board_x: delta.board_x, board_y: delta.board_y };
    if (!geometry(nextZone)) return false;
    const updates = new Map();
    for (const entry of delta.items) {
      if (entry === null || typeof entry !== 'object' || Array.isArray(entry) ||
          !identifier(entry.item_id) || updates.has(entry.item_id) ||
          !Number.isFinite(entry.board_x) || !Number.isFinite(entry.board_y)) return false;
      updates.set(entry.item_id, { board_x: entry.board_x, board_y: entry.board_y });
    }
    let matched = 0;
    const nextItems = updates.size === 0 ? latest.items : latest.items.slice();
    for (let i = 0; i < latest.items.length; i++) {
      const item = latest.items[i];
      if (item.zone_id !== delta.zone_id) continue;
      const update = updates.get(item.item_id);
      if (!update) return false;
      const nextItem = { ...item, board_x: update.board_x, board_y: update.board_y };
      if (!geometry(nextItem)) return false;
      nextItems[i] = nextItem;
      matched++;
    }
    if (matched !== updates.size) return false;
    const nextZones = latest.zones.slice();
    nextZones[zoneIndex] = nextZone;
    committed = revision;
    latest = { ...latest, revision: page.revision, zones: nextZones, items: nextItems };
    publish(latest);
    return true;
  }

  function change(page) {
    if (!uint64(page.revision)) invalid();
    const revision = BigInt(page.revision);
    if (revision > wanted) wanted = revision;
    if (page.zone_delta !== undefined) {
      if (applyZoneDelta(page, revision)) return;
      if (wanted > committed && !awaiting) request();
      return;
    }
    const row = page.replacement;
    if (!awaiting && latest && page.base === String(committed) && revision === committed + 1n &&
        row?.zone_id == null && validItem(row, latest.access_generation)) {
      const index = latest.items.findIndex(item => item.item_id === row.item_id);
      const old = latest.items[index];
      // A single replacement can't represent a change to any zone revision.
      if (old && old.zone_id == null && (version === 1 || BigInt(row.item_revision) > BigInt(old.item_revision))) {
        const nextItems = latest.items.slice();
        nextItems[index] = row;
        committed = revision;
        latest = { ...latest, revision: page.revision, items: nextItems };
        publish(latest);
        return;
      }
    }
    if (wanted > committed && !awaiting) request();
  }

  function append(page) {
    const { revision, space, offset, next, items: rows, access_generation: generation } = page;
    const v2 = page.catalog_version === 2;
    if (!v2 && (page.catalog_version !== undefined || page.zones !== undefined || page.space_id !== undefined || generation !== undefined)) invalid();
    const pageZones = v2 ? page.zones : [];
    if (!uint64(revision) || BigInt(revision) < committed || !Array.isArray(rows) || !Array.isArray(pageZones) ||
        rows.length + pageZones.length > 250 || typeof space?.title !== 'string' ||
        !['board', 'list'].includes(space.preferred_view)) invalid();
    if (v2 && (!title(space.title) || !identifier(page.space_id) || (spaceId !== undefined && page.space_id !== spaceId) ||
        !uint64(generation) || BigInt(generation) < generationFloor)) invalid();
    if (version !== undefined && version !== (v2 ? 2 : 1)) invalid();
    version = v2 ? 2 : 1;
    if (offset === 0) {
      if (current) {
        const newerGeneration = v2 && BigInt(generation) > BigInt(current.access_generation);
        if (BigInt(revision) < BigInt(current.revision) || (revision === current.revision && !newerGeneration) ||
            ++restarts > 3) invalid();
      }
      resetDraft();
      draftCursors = v2 && page.cursor_version === 1;
      draftDrag = draftCursors && page.drag_version === 1;
      draftZoneCommands = v2 && page.zone_commands_version === 1;
      draftZoneDrag = draftCursors && draftDrag && draftZoneCommands && page.zone_drag_version === 1;
      transfer = direct = true;
      draftFileStatus = v2 && page.file_status_version === 1;
      current = { revision, space: { title: space.title, preferred_view: space.preferred_view }, items: [], zones: [],
        ...(v2 && { catalog_version: 2, space_id: page.space_id, access_generation: generation }) };
    }
    if (!v2 || page.cursor_version !== 1) draftCursors = false;
    if (!draftCursors || page.drag_version !== 1) draftDrag = false;
    if (!v2 || page.zone_commands_version !== 1) draftZoneCommands = false;
    if (!draftCursors || !draftDrag || !draftZoneCommands || page.zone_drag_version !== 1) draftZoneDrag = false;
    if (!v2 || page.file_status_version !== 1) draftFileStatus = false;
    transfer = transfer && draftFileStatus && page.transfer_control_version === 1;
    direct = direct && transfer && page.direct_link_version === 1;
    if (!current || offset !== expected || revision !== current.revision || generation !== current.access_generation ||
        (v2 && page.space_id !== current.space_id) || current.space.title !== space.title ||
        current.space.preferred_view !== space.preferred_view || (pageZones.length && offset !== zones.size) ||
        zones.size + pageZones.length > maxItems || offset + rows.length > maxItems + zones.size) invalid();
    for (const zone of pageZones) {
      if (!identifier(zone?.zone_id) || zones.has(zone.zone_id) || !geometry(zone) ||
          !title(zone.title) || !uint64(zone.revision) || zone.revision === '0') invalid();
      zones.add(zone.zone_id);
      current.zones.push(zone);
    }
    for (const row of rows) {
      if (!validItem(row, generation) || items.has(row.item_id) ||
          (v2 && row.zone_id != null && !zones.has(row.zone_id))) invalid();
      items.add(row.item_id);
      current.items.push(row);
    }
    if (next !== undefined) {
      // Offsets count zones first, then all source cards, including hidden tombstones.
      if (!Number.isSafeInteger(next) || next <= offset || next < offset + rows.length + pageZones.length ||
          next > maxItems + zones.size) invalid();
      expected = next;
    }
    // Retain high-water marks even when a later malformed page forces a new draft.
    if (v2) generationFloor = BigInt(generation);
    if (BigInt(revision) > wanted) wanted = BigInt(revision);
  }

  return {
    currentItem(item) { return !awaiting && latest?.items.includes(item) === true; },
    currentCatalog() { return !awaiting ? latest : undefined; },
    canSendZoneCommands() {
      return !awaiting && latest?.catalog_version === 2 && latest?.zone_commands_version === 1;
    },
    refresh() { if (!awaiting) request(); },
    read(data) {
      if (!(data instanceof ArrayBuffer) || data.byteLength > 262144) invalid();
      let page;
      try { page = JSON.parse(decoder.decode(data)); }
      catch {
        if (version === 2 && awaiting) return restart();
        invalid();
      }
      if (page?.type === 'SPACE_CATALOG_CHANGED') {
        if (data.byteLength > Math.min(65536, maxFrameBytes)) invalid();
        return change(page);
      }
      if (page?.type !== 'SPACE_CATALOG_SNAPSHOT') return page;
      if (!awaiting) invalid();
      bytes += data.byteLength;
      if (bytes > maxBytes) invalid();
      try {
        if (data.byteLength > Math.min(65536, maxFrameBytes)) invalid();
        append(page);
      } catch (error) {
        if (version !== 2 && page.catalog_version !== 2) throw error;
        return restart();
      }
      if (page.next !== undefined) return request();
      if (BigInt(page.revision) < wanted) return restart();
      if (draftCursors) current.cursor_version = 1;
      if (draftDrag) current.drag_version = 1;
      if (draftZoneDrag) current.zone_drag_version = 1;
      if (transfer) current.transfer_control_version = 1;
      if (direct) current.direct_link_version = 1;
      if (draftFileStatus) current.file_status_version = 1;
      latest = draftZoneCommands ? { ...current, zone_commands_version: 1 } : current;
      resetDraft();
      awaiting = false;
      bytes = restarts = 0;
      committed = BigInt(latest.revision);
      publish(latest);
    },
  };
}
