/**
 * DownDone Stage 7 Web Guest Client.
 * Strict CSP compliant (zero inline scripts/styles, DOM-only text nodes) and STUN-only WebRTC.
 */

import { createTransferGuest } from './space-transfer.js';
import { sessionSigningKey, buildSpaceMove, canMoveCard, createSpaceZoneSender, signSpaceAnswer, buildSpaceJoin, buildSpaceResume, rememberDevice, loadDevice, forgetDevice } from './space-join.js';
import { connectCursorGuest } from './space-cursor.js';
import { createDragGuest, isDragEventFrame, isDragPreviewFrame } from './space-drag.js';
import { createCatalogReader } from './space-catalog.js';
import { createFileStatusGuest } from './space-file-status.js';
import { ZipStreamWriter } from './zip-stream.js';

const SPACE_ID_RE = /^[A-Za-z0-9_-]{8,128}$/;
const INVITE_ID_RE = /^[A-Za-z0-9_-]{4,128}$/;
const SECRET_B64U_RE = /^[A-Za-z0-9_-]{43}$/;
const STUN_URL_RE = /^stun:(?:[A-Za-z0-9.-]+|\[[0-9a-fA-F:]+\])(?::(\d{1,5}))?$/i;

export function parseSpaceInviteLocation(pathname, search, hash) {
  const pathMatch = /^\/space\/([A-Za-z0-9_-]{8,128})$/.exec(pathname || '');
  if (!pathMatch) {
    return { ok: false, error: 'INVALID_SPACE_URL' };
  }
  const spaceId = pathMatch[1];
  if (!SPACE_ID_RE.test(spaceId)) {
    return { ok: false, error: 'INVALID_SPACE_ID' };
  }

  const params = new URLSearchParams(search || '');
  if (params.has('secret') || params.has('token') || params.has('pin')) {
    return { ok: false, error: 'FORBIDDEN_QUERY_SECRET' };
  }
  const inviteId = params.get('i') || '';
  if (!INVITE_ID_RE.test(inviteId)) {
    return { ok: false, error: 'MISSING_OR_INVALID_INVITE_ID' };
  }

  const rawFragment = typeof hash === 'string' && hash.startsWith('#') ? hash.slice(1) : '';
  if (!SECRET_B64U_RE.test(rawFragment)) {
    return { ok: false, error: 'MISSING_OR_INVALID_SECRET' };
  }

  return {
    ok: true,
    spaceId,
    inviteId,
    secretB64: rawFragment,
  };
}

export function isSafeWebLinkUrl(rawUrl) {
  if (typeof rawUrl !== 'string') return false;
  const trimmed = rawUrl.trim();
  if (!trimmed || trimmed.length > 2048) return false;
  try {
    const parsed = new URL(trimmed);
    return (
      (parsed.protocol === 'http:' || parsed.protocol === 'https:') &&
      Boolean(parsed.hostname)
    );
  } catch {
    return false;
  }
}

export function isStunOnlyIceConfig(rtcConfig) {
  if (!rtcConfig || !Array.isArray(rtcConfig.iceServers)) {
    return false;
  }
  for (const server of rtcConfig.iceServers) {
    if (!server || server.username !== undefined || server.credential !== undefined) {
      return false;
    }
    const urls = Array.isArray(server.urls) ? server.urls : [server.urls];
    if (urls.length === 0) return false;
    for (const u of urls) {
      if (typeof u !== 'string' || !STUN_URL_RE.test(u.trim())) {
        return false;
      }
    }
  }
  return true;
}

export function renderSafeNoteText(rawText) {
  if (typeof rawText !== 'string') return '';
  return rawText.replace(/\0/g, '');
}

export function filterGuestCatalogItems(items, query) {
  if (!Array.isArray(items)) return [];
  const q = typeof query === 'string' ? query.trim().toLowerCase() : '';
  return items.filter((item) => {
    if (!item || item.deleted) return false;
    if (!q) return true;
    const title = String(item.title || '').toLowerCase();
    const owner = String(item.owner_display_name || item.ownerDisplayName || '').toLowerCase();
    const note = String(item.note_text || item.noteText || '').toLowerCase();
    return title.includes(q) || owner.includes(q) || note.includes(q);
  });
}

export function computeGuestSelectionSummary(items, selectedIds) {
  const idSet = selectedIds instanceof Set ? selectedIds : new Set(selectedIds || []);
  let selectedCount = 0;
  let totalBytes = 0;
  for (const item of items || []) {
    if (!item || item.deleted) continue;
    if (idSet.has(item.item_id) && item.kind === 'file' && item.availability === 'available') {
      selectedCount += 1;
      totalBytes += Number(item.file_size_bytes ?? item.sizeBytes ?? 0);
    }
  }
  return {
    selectedCount,
    totalBytes,
    downloadMode: selectedCount === 0 ? 'none' : selectedCount === 1 ? 'direct' : 'zip',
  };
}

export function sanitizeBoardCardPosition(item, index = 0) {
  const col = index % 4;
  const row = Math.floor(index / 4);
  const x = Number.isFinite(item?.board_x) ? item.board_x : 40 + col * 260;
  const y = Number.isFinite(item?.board_y) ? item.board_y : 40 + row * 190;
  const width = Math.max(160, Number.isFinite(item?.board_width) ? item.board_width : 240);
  const height = Math.max(100, Number.isFinite(item?.board_height) ? item.board_height : 160);
  const zIndex = Number.isInteger(item?.board_z_index) ? Math.max(1, item.board_z_index) : index + 1;
  return { x, y, width, height, zIndex };
}

export function computeGuestBoardBounds(items) {
  const active = (items || []).filter((i) => i && !i.deleted);
  if (active.length === 0) return null;
  let minX = Number.POSITIVE_INFINITY;
  let minY = Number.POSITIVE_INFINITY;
  let maxX = Number.NEGATIVE_INFINITY;
  let maxY = Number.NEGATIVE_INFINITY;
  active.forEach((item, idx) => {
    const pos = sanitizeBoardCardPosition(item, idx);
    minX = Math.min(minX, pos.x);
    minY = Math.min(minY, pos.y);
    maxX = Math.max(maxX, pos.x + pos.width);
    maxY = Math.max(maxY, pos.y + pos.height);
  });
  return { min_x: minX, min_y: minY, max_x: maxX, max_y: maxY };
}

// Only a drop or an arrow key submits a command. The preview never mutates the catalog.
export function bindCardMove(handle, card, board, item, submit) {
  let drag;
  const destination = event => ({
    x: Math.max(0, item.board_x + (event.clientX - drag.x) + (board.scrollLeft - drag.left)),
    y: Math.max(0, item.board_y + (event.clientY - drag.y) + (board.scrollTop - drag.top)),
  });
  const cancel = () => {
    if (!drag) return;
    const { id } = drag;
    drag = null;
    card.style.transform = '';
    if (handle.hasPointerCapture(id)) handle.releasePointerCapture(id);
  };
  handle.classList.add('space-move-handle');
  handle.tabIndex = 0;
  handle.dataset.cardId = item.item_id;
  handle.title = 'Drag or use arrow keys to move. Press Escape to cancel a drag.';
  handle.addEventListener('pointerdown', event => {
    if (drag || !event.isPrimary || event.button !== 0) return;
    handle.focus({ preventScroll: true });
    handle.setPointerCapture(event.pointerId);
    drag = { id: event.pointerId, x: event.clientX, y: event.clientY, left: board.scrollLeft, top: board.scrollTop };
  });
  handle.addEventListener('pointermove', event => {
    if (drag?.id !== event.pointerId) return;
    const { x, y } = destination(event);
    card.style.transform = `translate(${x - item.board_x}px, ${y - item.board_y}px)`;
  });
  handle.addEventListener('pointerup', event => {
    if (drag?.id !== event.pointerId) return;
    const { x, y } = destination(event);
    cancel();
    if (x !== item.board_x || y !== item.board_y) submit(item, x, y);
  });
  for (const type of ['pointercancel', 'lostpointercapture']) {
    handle.addEventListener(type, event => { if (drag?.id === event.pointerId) cancel(); });
  }
  handle.addEventListener('keydown', event => {
    if (event.key === 'Escape') return cancel();
    if (drag || event.altKey || event.ctrlKey || event.metaKey) return;
    const step = event.shiftKey ? 10 : 1;
    let x = item.board_x;
    let y = item.board_y;
    switch (event.key) {
      case 'ArrowLeft': x -= step; break;
      case 'ArrowRight': x += step; break;
      case 'ArrowUp': y -= step; break;
      case 'ArrowDown': y += step; break;
      default: return;
    }
    event.preventDefault();
    if (!event.repeat && x >= 0 && y >= 0) submit(item, x, y);
  });
}

function formatSize(bytes) {
  if (!Number.isFinite(bytes) || bytes < 1024) return `${Math.max(0, Math.round(bytes || 0))} B`;
  const units = ['KB', 'MB', 'GB', 'TB'];
  let val = bytes / 1024;
  let idx = 0;
  while (val >= 1024 && idx < units.length - 1) {
    val /= 1024;
    idx += 1;
  }
  return `${val.toFixed(1)} ${units[idx]}`;
}

function buildGuestDom() {
  if (typeof window === 'undefined' || typeof document === 'undefined') {
    return null;
  }
  return {
    heading: document.getElementById('space-heading'),
    statusLine: document.getElementById('space-status-line'),
    modeBadge: document.getElementById('space-mode-badge'),
    roleBadge: document.getElementById('space-role-badge'),
    joinCard: document.getElementById('space-join-card'),
    joinNameInput: document.getElementById('guest-name-input'),
    pinInput: document.getElementById('guest-pin-input'),
    remember: document.getElementById('space-remember'),
    returning: document.getElementById('space-return'),
    resume: document.getElementById('space-resume'),
    forget: document.getElementById('space-forget'),
    newJoin: document.getElementById('space-new-join'),
    joinBtn: document.getElementById('space-join-btn'),
    catalogCard: document.getElementById('space-catalog-card'),
    searchInput: document.getElementById('space-search-input'),
    viewListBtn: document.getElementById('space-view-list-btn'),
    viewBoardBtn: document.getElementById('space-view-board-btn'),
    showAllBtn: document.getElementById('space-show-all-btn'),
    selectAllBtn: document.getElementById('space-select-all-btn'),
    clearSelBtn: document.getElementById('space-clear-sel-btn'),
    selectionSummary: document.getElementById('space-selection-summary'),
    downloadBtn: document.getElementById('space-download-btn'),
    listContainer: document.getElementById('space-list-container'),
    boardContainer: document.getElementById('space-board-container'),
    catalogEmpty: document.getElementById('space-catalog-empty'),
    transferStatus: document.getElementById('space-transfer-status'),
    errorCard: document.getElementById('space-error-card'),
    errorText: document.getElementById('space-error-text'),
  };
}

async function initGuestApp() {
  const dom = buildGuestDom();
  if (!dom) return;

  const parsed = parseSpaceInviteLocation(
    window.location.pathname,
    window.location.search,
    window.location.hash,
  );

  // Capture #secret strictly in closure memory and strip from browser history immediately.
  if (window.location.hash) {
    try {
      window.history.replaceState(null, '', window.location.pathname + window.location.search);
    } catch {
      // Ignore restricted history state environments
    }
  }

  const showError = (headline, detail) => {
    if (dom.statusLine) dom.statusLine.textContent = headline;
    if (dom.joinCard) dom.joinCard.hidden = true;
    if (dom.catalogCard) dom.catalogCard.hidden = true;
    if (dom.errorCard) dom.errorCard.hidden = false;
    if (dom.errorText) dom.errorText.textContent = detail;
  };

  // A previously enrolled device can reopen a history entry with no fragment.
  const pathId = /^\/space\/([\w-]{8,128})$/.exec(window.location.pathname)?.[1];
  const resumeOnly = !parsed.ok && pathId && ['MISSING_OR_INVALID_SECRET', 'MISSING_OR_INVALID_INVITE_ID'].includes(parsed.error);
  if (resumeOnly) parsed.spaceId = pathId;
  let saved = null;
  if (parsed.ok || resumeOnly) {
    try { saved = await loadDevice(parsed.spaceId); }
    catch { dom.remember.disabled = true; }
  }
  if (!parsed.ok && !saved) {
    showError('Invalid invite link', 'This shared space link is missing a valid invite key.');
    return;
  }

  const state = {
    viewMode: 'list',
    searchQuery: '',
    items: [],
    zones: [],
    selectedIds: new Set(),
    thumbnails: new Map(),
    ws: null,
    pc: null,
    dc: null,
    role: 'viewer',
    move: null,
    beginDrag: null, previewDrag: null, cancelDrag: null, finishDrag: null,
    dragPosition: null, activeDrags: null, dragSubscribed: null, onDrag: null,
    fileStatus: null, allFileStatuses: null, fileStatusSubscribed: null, onFileStatus: null,
    publishCursor: null, hideCursor: null, onCursor: null,
  };
  if (dom.catalogCard) {
    for (const name of ['downloadFile', 'fileDownloads', 'downloadResult', 'forgetDownload',
                        'pauseDownload', 'resumeDownload', 'cancelDownload']) {
      dom.catalogCard[name] = (...args) => state.transfers?.[name](...args);
    }
    dom.catalogCard.requestTransfer = id => state.transfers?.requestTransfer(id) ?? null;
    dom.catalogCard.cancelTransfer = id => state.transfers?.cancelTransfer(id) ?? false;
    dom.catalogCard.activeTransferGrants = () => state.transfers?.activeTransferGrants() ?? [];
    dom.catalogCard.readyTransferIds = () => state.transfers?.readyTransferIds() ?? [];
    dom.catalogCard.getLiveFileStatus = (itemId, expectedContentVersion) =>
      state.fileStatus ? state.fileStatus(itemId, expectedContentVersion) : null;
    dom.catalogCard.getAllLiveFileStatuses = () =>
      state.allFileStatuses ? state.allFileStatuses() : Object.create(null);
    dom.catalogCard.isFileStatusSubscribed = () =>
      state.fileStatusSubscribed ? state.fileStatusSubscribed() : false;
  }

  // Public catalog snapshots remain immutable. Derive the controls from the
  // current verification stream and preserve an offline marker for old hosts.
  const visibleItems = () => state.items.map(item => {
    if (item.kind !== 'file') return item;
    const status = state.fileStatus?.(item.item_id);
    return { ...item, availability: status?.isOriginalVerified ? 'available' : status?.effectiveAvailability === 'available' ? 'pending' : status?.effectiveAvailability || 'offline' };
  });
  let refreshPending = false;
  const renderCatalog = () => {
    const items = visibleItems();
    const filtered = filterGuestCatalogItems(items, state.searchQuery);
    const summary = computeGuestSelectionSummary(items, state.selectedIds);
    if (dom.selectionSummary) {
      dom.selectionSummary.textContent =
        summary.selectedCount === 0
          ? '0 selected'
          : `${summary.selectedCount} selected (${formatSize(summary.totalBytes)})`;
    }
    if (dom.downloadBtn) {
      dom.downloadBtn.disabled = summary.selectedCount === 0;
      dom.downloadBtn.textContent =
        summary.downloadMode === 'zip' ? 'Download ZIP' : 'Download Selected';
    }

    const isBoard = state.viewMode === 'board';
    if (dom.viewListBtn) dom.viewListBtn.classList.toggle('is-active', !isBoard);
    if (dom.viewBoardBtn) dom.viewBoardBtn.classList.toggle('is-active', isBoard);
    if (dom.showAllBtn) dom.showAllBtn.hidden = !isBoard;
    if (dom.listContainer) dom.listContainer.hidden = isBoard;
    if (dom.boardContainer) dom.boardContainer.hidden = !isBoard;
    if (dom.catalogEmpty) dom.catalogEmpty.hidden = filtered.length > 0;

    if (dom.listContainer) {
      dom.listContainer.replaceChildren();
      if (!isBoard) {
        for (const item of filtered) {
          const row = document.createElement('div');
          row.className = 'space-list-row';
          if (item.kind === 'file' && item.availability === 'available') {
            const cb = document.createElement('input');
            cb.type = 'checkbox';
            cb.className = 'space-checkbox';
            cb.checked = state.selectedIds.has(item.item_id);
            cb.addEventListener('change', () => {
              if (cb.checked) state.selectedIds.add(item.item_id);
              else state.selectedIds.delete(item.item_id);
              renderCatalog();
            });
            row.appendChild(cb);
          }

          const thumbUrl = state.thumbnails.get(item.item_id);
          if (thumbUrl) {
            const img = document.createElement('img');
            img.className = 'space-thumb-img';
            img.src = thumbUrl;
            img.alt = String(item.title || 'Preview');
            row.appendChild(img);
          }

          const main = document.createElement('div');
          main.className = 'space-item-main';
          const titleEl = document.createElement('p');
          titleEl.className = 'space-item-title';
          titleEl.textContent = String(item.title || 'Untitled');
          main.appendChild(titleEl);

          if (item.kind === 'note' && item.note_text != null) {
            const noteEl = document.createElement('p');
            noteEl.className = 'space-note-body';
            noteEl.textContent = renderSafeNoteText(item.note_text);
            main.appendChild(noteEl);
          } else if (item.kind === 'link' && item.link_url) {
            if (isSafeWebLinkUrl(item.link_url)) {
              const linkEl = document.createElement('a');
              linkEl.className = 'space-link-anchor';
              linkEl.href = item.link_url;
              linkEl.target = '_blank';
              linkEl.rel = 'noopener noreferrer';
              linkEl.textContent = item.link_url;
              main.appendChild(linkEl);
            } else {
              const blockedEl = document.createElement('p');
              blockedEl.className = 'space-muted';
              blockedEl.textContent = 'Unsafe link blocked';
              main.appendChild(blockedEl);
            }
          }

          const metaEl = document.createElement('p');
          metaEl.className = 'space-muted';
          const owner = String(item.owner_display_name || item.author_device_id || '');
          const sizePart =
            item.file_size_bytes != null ? ` · ${formatSize(Number(item.file_size_bytes))}` : '';
          metaEl.textContent = `${owner}${sizePart}`;
          main.appendChild(metaEl);
          row.appendChild(main);

          const badge = document.createElement('span');
          badge.className =
            item.availability === 'available'
              ? 'space-badge space-badge-ok'
              : 'space-badge space-badge-warn';
          badge.textContent =
            item.availability === 'owner_offline'
              ? 'Owner offline'
              : item.availability === 'available'
                ? 'Available'
                : String(item.availability || 'Unavailable');
          row.appendChild(badge);
          dom.listContainer.appendChild(row);
        }
      }
    }

    if (dom.boardContainer) {
      const focused = document.activeElement?.dataset?.cardId;
      dom.boardContainer.replaceChildren();
      if (isBoard) {
        filtered.forEach((item, idx) => {
          const pos = sanitizeBoardCardPosition(item, idx);
          const card = document.createElement('article');
          card.className = 'space-board-card';
          card.style.left = `${pos.x}px`;
          card.style.top = `${pos.y}px`;
          card.style.width = `${pos.width}px`;
          card.style.minHeight = `${pos.height}px`;
          card.style.zIndex = String(pos.zIndex);

          const titleEl = document.createElement('p');
          titleEl.className = 'space-item-title';
          titleEl.textContent = String(item.title || 'Untitled');
          card.appendChild(titleEl);

          const thumbUrl = state.thumbnails.get(item.item_id);
          if (thumbUrl) {
            const img = document.createElement('img');
            img.className = 'space-board-thumb';
            img.src = thumbUrl;
            img.alt = String(item.title || 'Preview');
            card.appendChild(img);
          }

          if (item.kind === 'note' && item.note_text != null) {
            const noteEl = document.createElement('p');
            noteEl.className = 'space-note-body';
            noteEl.textContent = renderSafeNoteText(item.note_text);
            card.appendChild(noteEl);
          } else if (item.kind === 'link' && isSafeWebLinkUrl(item.link_url)) {
            const a = document.createElement('a');
            a.className = 'space-link-anchor';
            a.href = item.link_url;
            a.target = '_blank';
            a.rel = 'noopener noreferrer';
            a.textContent = item.link_url;
            card.appendChild(a);
          }

          const meta = document.createElement('p');
          meta.className = 'space-muted';
          meta.textContent = String(item.owner_display_name || item.author_device_id || '');
          card.appendChild(meta);
          if (state.move && canMoveCard(state.role, item)) {
            bindCardMove(titleEl, card, dom.boardContainer, item, state.move);
          }
          dom.boardContainer.appendChild(card);
          if (focused && focused === item.item_id) titleEl.focus({ preventScroll: true });
        });
      }
    }
  };

  let downloadPending = false;
  const triggerDownloadSelected = async () => {
    const selectedFiles = visibleItems().filter(
      (i) => i.kind === 'file' && i.availability === 'available' && state.selectedIds.has(i.item_id),
    );
    if (selectedFiles.length === 0) return;
    if (!state.dc || state.dc.readyState !== 'open') {
      if (dom.transferStatus) {
        dom.transferStatus.hidden = false;
        dom.transferStatus.textContent = 'Peer DataChannel unavailable — waiting for owner connection.';
      }
      return;
    }

    const requestFileBytes = async (itemId, sink) => {
      const queue = state.transfers;
      const id = await queue?.downloadFile(itemId, undefined, sink);
      if (!id) {
        await sink?.abort();
        throw new Error('Download unavailable');
      }
      return new Promise((resolve, reject) => {
        const progress = document.createTextNode('');
        const pause = document.createElement('button');
        const cancel = document.createElement('button');
        pause.type = cancel.type = 'button';
        cancel.textContent = 'Cancel';
        cancel.onclick = () => queue.cancelDownload(id);
        pause.onclick = () => {
          if (queue.fileDownloads().find(row => row.id === id)?.state === 'paused') void queue.resumeDownload(id);
          else queue.pauseDownload(id);
        };
        dom.transferStatus?.replaceChildren(progress, pause, cancel);
        function changed() {
          const t = queue.fileDownloads().find(row => row.id === id);
          if (t && ['connecting', 'receiving', 'paused'].includes(t.state)) {
            progress.data = t.state + ' ' + formatSize(t.bytes) + ' / ' + formatSize(t.total) +
              (t.speed ? ' (' + formatSize(t.speed) + '/s)' : '') + ' ';
            pause.textContent = t.state === 'paused' ? 'Resume' : 'Pause';
            return;
          }
          dom.catalogCard.removeEventListener('space-download', changed);
          const result = queue.downloadResult(id);
          queue.forgetDownload(id);
          if (result || (sink && t?.state === 'completed')) resolve(result);
          else reject(new Error('Download interrupted'));
        }
        dom.catalogCard.addEventListener('space-download', changed);
        changed();
      });
    };

    if (dom.transferStatus) {
      dom.transferStatus.hidden = false;
      dom.transferStatus.textContent = `Downloading ${selectedFiles.length} item(s)…`;
    }

    if (selectedFiles.length === 1) {
      const single = selectedFiles[0];
      if (Number(single.file_size_bytes) > 128 * 1024 * 1024 && window.showSaveFilePicker) {
        const handle = await window.showSaveFilePicker({ suggestedName: single.file_display_name || single.title || 'download' });
        await requestFileBytes(single.item_id, (await handle.createWritable()).getWriter());
        if (dom.transferStatus) dom.transferStatus.textContent = 'Download complete.';
        return;
      }
      const bytes = await requestFileBytes(single.item_id);
      const blob = new Blob([bytes], { type: single.mime_type || 'application/octet-stream' });
      const url = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = url;
      a.download = single.file_display_name || single.title || 'download';
      document.body.appendChild(a);
      a.click();
      a.remove();
      URL.revokeObjectURL(url);
    } else {
      const zipParts = [];
      const writer = new ZipStreamWriter((chunk) => {
        zipParts.push(chunk);
      });
      for (const f of selectedFiles) {
        const bytes = await requestFileBytes(f.item_id);
        await writer.beginEntry(f.file_relative_path || f.title || f.item_id);
        await writer.writeChunk(new Uint8Array(await bytes.arrayBuffer()));
        await writer.endEntry();
      }
      await writer.finalize();
      const zipBlob = new Blob(zipParts, { type: 'application/zip' });
      const url = URL.createObjectURL(zipBlob);
      const a = document.createElement('a');
      a.href = url;
      a.download = `${(dom.heading?.textContent || 'shared-space').trim() || 'shared-space'}.zip`;
      document.body.appendChild(a);
      a.click();
      a.remove();
      URL.revokeObjectURL(url);
    }
    if (dom.transferStatus) {
      dom.transferStatus.textContent = 'Download complete.';
    }
  };

  const connectWebSocketJoin = (displayName, pin, previous = null, remember = false) => {
    const wsProto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const ws = new WebSocket(`${wsProto}//${window.location.host}/ws/v1/spaces`);
    state.ws = ws;

    let join;
    let rtcConfig;
    let organizerId;
    let challenged = false;
    let movePending = null;
    let moveTimeout;
    let zoneSender = null;
    let cursors;
    let drags = null;
    let fileStatuses = null;
    const candidates = [];
    const settleMove = (result) => {
      const pending = movePending;
      if (!pending) return;
      clearTimeout(moveTimeout);
      movePending = null;
      pending.resolve?.(result);
    };
    const stop = (detail, clearReason = 'organizer_offline') => {
      if (state.ws !== ws) return;
      clearTimeout(timer);
      settleMove({ id: movePending?.id ?? null, status: 'ended' });
      state.transfers?.close();
      state.transfers = null;
      fileStatuses?.close(clearReason);
      fileStatuses = null;
      state.fileStatus = null;
      state.allFileStatuses = null;
      state.fileStatusSubscribed = null;
      drags?.close();
      drags = null;
      cursors?.close();
      state.publishCursor = state.hideCursor = null;
      state.beginDrag = state.beginZoneDrag = state.previewDrag = state.cancelDrag = null;
      state.finishDrag = state.finishZoneDrag = null;
      state.dragPosition = state.zoneDragPosition = state.activeDrags = null;
      state.dragSubscribed = state.zoneDragSubscribed = null;
      zoneSender?.reset();
      zoneSender = null;
      state.move = null;
      state.sendZoneCommand = null;
      state.retryZoneCommand = null;
      state.items = [];
      state.zones = [];
      state.thumbnails.clear();
      state.selectedIds.clear();
      dom.boardContainer?.replaceChildren();
      dom.listContainer?.replaceChildren();
      state.ws = null;
      ws.close();
      state.dc?.close();
      state.pc?.close();
      state.dc = state.pc = null;
      if (organizerId) {
        showError('Session ended', detail);
      } else {
        dom.statusLine.textContent = detail;
        dom.joinBtn.disabled = false;
        if (previous) dom.resume.focus();
        else dom.pinInput.focus();
      }
    };
    let timer = setTimeout(() => stop('The organizer did not respond. Try again.'), 30000);
    ws.addEventListener('close', () => stop('Disconnected from the space.'));
    ws.addEventListener('error', () => stop('Could not connect to the space.'));

    const receive = async (event) => {
      if (state.ws !== ws) return;
      const msg = JSON.parse(event.data);
      if (msg.spaceId !== undefined && msg.spaceId !== parsed.spaceId) return;
      if (msg.type === 'CHALLENGE' && !challenged) {
        challenged = msg.nonce;
        join = previous ? await buildSpaceResume(previous, msg.nonce)
          : await buildSpaceJoin({ ...parsed, nonce: msg.nonce, displayName, pin, remember });
        pin = '';
        if (state.ws === ws) ws.send(JSON.stringify(join));
      } else if (msg.type === 'SPACE_JOIN_PENDING' && join && msg.peerId === join.deviceId) {
        rtcConfig = { iceServers: msg.iceServers };
        if (!isStunOnlyIceConfig(rtcConfig)) {
          stop('Only STUN ICE configuration is allowed.');
          return;
        }
        dom.statusLine.textContent = 'Checking access…';
      } else if (msg.type === 'SPACE_APPROVAL_PENDING' && join && msg.peerId === join.deviceId && !organizerId) {
        clearTimeout(timer);
        timer = setTimeout(() => stop('Approval timed out. Try again.'), 300000);
        dom.statusLine.textContent = 'Waiting for organizer approval…';
      } else if (msg.type === 'SPACE_PAUSED') {
        stop('The organizer paused this space.', 'space_paused');
      } else if (msg.type === 'SPACE_SAVED') {
        stop('This board was saved. Ask the organizer for a new invitation.', 'space_closed');
      } else if (msg.type === 'SPACE_ADMITTED' && !organizerId && rtcConfig &&
                 msg.peerId === join.deviceId && msg.organizerDeviceId) {
        clearTimeout(timer);
        timer = setTimeout(() => stop('Could not establish a direct connection to the organizer.'), 30000);
        organizerId = msg.organizerDeviceId;
        state.role = msg.role;
        if (join.membership === 'enroll') {
          void rememberDevice(join).catch(() => {
            dom.transferStatus.textContent = 'Cannot remember this device. A new invitation will be required next time.';
          });
        }
        if (dom.joinCard) dom.joinCard.hidden = true;
        if (dom.catalogCard) dom.catalogCard.hidden = false;
        if (dom.roleBadge) {
          dom.roleBadge.hidden = false;
          dom.roleBadge.textContent = msg.role === 'member' ? 'Member' : 'Viewer';
        }
        if (dom.statusLine) dom.statusLine.textContent = 'Admitted — establishing P2P connection…';
        const pc = new RTCPeerConnection(rtcConfig);
        state.pc = pc;
        pc.addEventListener('connectionstatechange', () => {
          if (pc.connectionState === 'failed') stop('Direct connection failed.');
        });
        pc.addEventListener('icecandidate', (ev) => {
          if (ev.candidate && state.ws === ws && ws.readyState === WebSocket.OPEN) {
            ws.send(
              JSON.stringify({
                type: 'SPACE_ICE_CANDIDATE',
                spaceId: parsed.spaceId,
                toPeerId: organizerId,
                candidate: ev.candidate.candidate,
                sdpMid: ev.candidate.sdpMid,
                sdpMLineIndex: ev.candidate.sdpMLineIndex,
              }),
            );
          }
        });
        pc.addEventListener('datachannel', (ev) => {
          if (state.ws !== ws) return;
          const dc = ev.channel;
          if (dc.label !== 'downdone-space-v1' || !dc.ordered || dc.maxRetransmits !== null ||
              dc.maxPacketLifeTime !== null || state.dc) { dc.close(); return; }
          state.dc = dc;
          dc.binaryType = 'arraybuffer';
          cursors = connectCursorGuest({
            pc, selfId: join.deviceId, role: state.role, spaceId: parsed.spaceId,
            current: () => state.ws === ws && state.dc === dc && dc.readyState === 'open',
            onCursor: frame => state.onCursor?.(frame),
            onMessage: data => (drags ? (drags.receivePreview(data) || isDragPreviewFrame(data)) : false),
            onDetach: () => drags?.reset(),
          });
          drags = createDragGuest({
            selfId: join.deviceId,
            role: () => state.role,
            spaceId: parsed.spaceId,
            current: () => state.ws === ws && state.dc === dc && dc.readyState === 'open',
            sendControl: frame => {
              if (state.ws !== ws || state.dc !== dc || dc.readyState !== 'open') return false;
              dc.send(frame);
              return true;
            },
            sendPreview: bytes => cursors.sendUnordered(bytes),
            isPreviewOpen: () => cursors.isOpen(),
            isUnorderedAttached: () => cursors.isAttached(),
            zoneDrag: true,
            onDrag: event => {
              state.onDrag?.(event);
              dom.boardContainer?.dispatchEvent(new CustomEvent('space-drag', { detail: { ...event } }));
            },
          });
          state.publishCursor = cursors.publish;
          state.hideCursor = cursors.hide;
          state.beginDrag = item => drags?.begin(item) ?? false;
          state.beginZoneDrag = zone => drags?.beginZone(zone) ?? false;
          state.previewDrag = (token, x, y) => drags?.preview(token, x, y) ?? false;
          state.cancelDrag = token => drags?.cancel(token) ?? false;
          state.dragPosition = itemOrId => drags?.displayPosition(itemOrId) ?? null;
          state.zoneDragPosition = zoneOrId => drags?.displayZonePosition(zoneOrId) ?? null;
          state.activeDrags = () => drags?.activeDrags() ?? [];
          state.dragSubscribed = () => drags?.subscribed() ?? false;
          state.zoneDragSubscribed = () => drags?.zoneDragSubscribed() ?? false;
          fileStatuses = createFileStatusGuest({
            spaceId: parsed.spaceId,
            current: () => state.ws === ws && state.dc === dc && dc.readyState === 'open',
            sendControl: frame => {
              if (state.ws !== ws || state.dc !== dc || dc.readyState !== 'open') return false;
              dc.send(frame);
              return true;
            },
            getMaxMessageSize: () => pc.sctp?.maxMessageSize || 32768,
            onEvent: fsEvent => {
              state.transfers?.reconcile();
              if (!refreshPending) {
                refreshPending = true;
                requestAnimationFrame(() => {
                  refreshPending = false;
                  if (state.dc === dc) renderCatalog();
                });
              }
              state.onFileStatus?.(fsEvent);
              const target = dom.boardContainer || dom.catalogCard;
              target?.dispatchEvent(new CustomEvent('space-file-status', { detail: fsEvent, bubbles: true }));
            },
          });
          state.fileStatus = (itemId, expectedContentVersion) =>
            fileStatuses?.fileStatus(itemId, expectedContentVersion) ?? null;
          state.allFileStatuses = () => fileStatuses?.allFileStatuses() ?? Object.create(null);
          state.fileStatusSubscribed = () => fileStatuses?.subscribed() ?? false;
          state.transfers = createTransferGuest({
            selfId: join.deviceId, spaceId: parsed.spaceId, organizerId,
            organizerPublicKeyB64: msg.organizerPublicKeyB64, iceServers: rtcConfig.iceServers,
            status: id => fileStatuses?.fileStatus(id),
            owner: id => state.items.find(item => item.item_id === id && item.kind === 'file')?.author_device_id,
            metadata: id => ({ size: Number(state.items.find(row => row.item_id === id)?.file_size_bytes) }),
            onDownload: detail => dom.catalogCard?.dispatchEvent(new CustomEvent('space-download', { detail, bubbles: true })),
            async sign(bytes) {
              const sig = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, sessionSigningKey(join), bytes);
              return btoa(String.fromCharCode(...new Uint8Array(sig))).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
            },
            send(frame) {
              const data = new TextEncoder().encode(JSON.stringify(frame));
              if (state.dc !== dc || dc.readyState !== 'open' || dc.bufferedAmount + data.length > 524288 ||
                  data.length > Math.min(pc.sctp?.maxMessageSize || 32768, 32768)) return false;
              dc.send(data);
              return true;
            },
          });
          const reader = createCatalogReader(frame => {
            clearTimeout(timer);
            timer = setTimeout(() => stop('Catalog timed out.'), 30000);
            dc.send(frame);
          }, catalog => {
            clearTimeout(timer);
            state.items = catalog.items;
            state.zones = catalog.zones;
            cursors.sync(catalog);
            drags?.sync(catalog);
            fileStatuses?.sync(catalog);
            state.transfers?.configure(fileStatuses?.subscribed() ? catalog : null);
            zoneSender?.onCatalogPublished(catalog);
            if (dom.heading) dom.heading.textContent = catalog.space.title;
            if (catalog.space.preferred_view === 'board') state.viewMode = 'board';
            renderCatalog();
          }, parsed.spaceId, pc.sctp?.maxMessageSize || 65536);
          zoneSender = createSpaceZoneSender({
            getSession: () => (state.ws === ws && organizerId && !movePending ? join : null),
            getRole: () => state.role,
            getChannel: () => state.dc,
            getMaxMessageSize: () => pc.sctp?.maxMessageSize,
            reader,
            canSendZoneDrag: () => drags?.zoneDragSubscribed() === true,
          });
          state.sendZoneCommand = (command) => zoneSender.send(command);
          state.retryZoneCommand = (prepared) => zoneSender.retry(prepared);
          const refresh = () => reader.refresh();
          const resolveMoveItem = (item) => {
            const catalog = reader.currentCatalog();
            if (!catalog || !item || item.deleted || item.zone_id != null) return null;
            const cur = catalog.items.find(row => row?.item_id === item.item_id);
            if (!cur || cur.deleted || cur.zone_id != null ||
                cur.item_revision !== item.item_revision ||
                cur.access_generation !== item.access_generation ||
                !canMoveCard(state.role, cur)) return null;
            return cur;
          };
          const submitMove = async (item, x, y, dragToken = undefined) => {
            if (state.ws !== ws || dc.readyState !== 'open' || movePending || zoneSender?.isBusy()) return null;
            const cur = resolveMoveItem(item);
            if (!cur) return null;
            if (dragToken !== undefined && !drags?.canFinish(cur, x, y, dragToken)) return null;
            let resolveResult;
            const resultPromise = new Promise(resolve => { resolveResult = resolve; });
            movePending = { id: null, resolve: resolveResult };
            try {
              const { id, frame } = await buildSpaceMove(join, state.role, cur, x, y, dragToken);
              if (state.ws !== ws || dc.readyState !== 'open' || zoneSender?.isBusy()) {
                settleMove(null);
                return null;
              }
              const stillCurrent = resolveMoveItem(cur);
              if (!stillCurrent || (dragToken !== undefined && !drags?.canFinish(stillCurrent, x, y, dragToken))) {
                settleMove(null);
                dom.statusLine.textContent = 'The card changed. Try moving it again.';
                return null;
              }
              movePending.id = id;
              dc.send(frame);
              dom.statusLine.textContent = 'Waiting for the organizer to confirm the move…';
              moveTimeout = setTimeout(() => {
                if (state.ws !== ws) {
                  settleMove({ id, status: 'ended' });
                  return;
                }
                settleMove({ id, status: 'timeout' });
                dom.statusLine.textContent = 'Move not confirmed. Refreshing the board.';
                refresh();
              }, 10000);
              return await resultPromise;
            } catch {
              settleMove(null);
              if (state.ws === ws) dom.statusLine.textContent = 'Could not send the move.';
              return null;
            }
          };
          state.move = (item, x, y) => submitMove(item, x, y);
          state.finishDrag = async (item, x, y, dragToken) => {
            if (typeof dragToken !== 'string') return null;
            if (item?.zone_id != null) {
              if (state.ws !== ws || dc.readyState !== 'open' || movePending || !zoneSender ||
                  !drags?.canFinish(item, x, y, dragToken)) return null;
              const catalog = reader.currentCatalog();
              const parentZone = catalog?.zones.find(z => z?.zone_id === item.zone_id);
              if (!parentZone) return null;
              try {
                return await zoneSender.finishDrag(
                  { action: 'move_canvas_item', item_id: item.item_id, target_world_origin: { x, y } },
                  dragToken,
                  {
                    expectedItemRevision: item.item_revision,
                    expectedZoneId: item.zone_id,
                    expectedZoneRevision: parentZone.revision,
                  },
                );
              } catch {
                if (state.ws === ws) dom.statusLine.textContent = 'Could not send the move.';
                return null;
              }
            }
            return submitMove(item, x, y, dragToken);
          };
          state.finishZoneDrag = async (zone, x, y, dragToken) => {
            if (typeof dragToken !== 'string' || state.ws !== ws || dc.readyState !== 'open' ||
                movePending || !zoneSender || !drags?.canFinishZone(zone, x, y, dragToken)) return null;
            try {
              return await zoneSender.finishDrag(
                { action: 'move_zone', zone_id: zone.zone_id, world_origin: { x, y } },
                dragToken,
                { expectedZoneRevision: zone.revision },
              );
            } catch {
              if (state.ws === ws) dom.statusLine.textContent = 'Could not send the move.';
              return null;
            }
          };
          dc.addEventListener('close', () => {
            if (state.ws === ws) stop('Catalog connection closed.');
          });
          const openCatalog = () => {
            if (state.ws !== ws || state.dc !== dc) return;
            if (dom.statusLine) dom.statusLine.textContent = 'Connected to space';
            refresh();
          };
          if (dc.readyState === 'open') openCatalog();
          else dc.addEventListener('open', openCatalog, { once: true });
          dc.addEventListener('message', (dcEv) => {
            try {
              if (state.ws !== ws) return;
              if (fileStatuses && fileStatuses.receiveFrame(dcEv.data)) return;
              if (drags && (drags.receiveEvent(dcEv.data) || isDragEventFrame(dcEv.data))) return;
              if (dcEv.data instanceof ArrayBuffer && dcEv.data.byteLength <= 32768 &&
                  state.transfers?.receive(JSON.parse(new TextDecoder().decode(dcEv.data)))) return;
              const inner = reader.read(dcEv.data);
              if (inner === undefined) return;
              if (inner.type === 'SPACE_ZONE_RESULT') {
                zoneSender?.handleResult(inner, dc, dcEv.data instanceof ArrayBuffer ? dcEv.data.byteLength : Infinity);
                return;
              }
              if (inner.type === 'SPACE_MOVE_RESULT') {
                if (!movePending?.id || inner.id !== movePending.id) return;
                const moveId = movePending.id;
                if (inner.status === 'applied') {
                  settleMove({ id: moveId, status: 'applied' });
                  dom.statusLine.textContent = 'Move confirmed.';
                } else if (inner.status === 'duplicate') {
                  settleMove({ id: moveId, status: 'duplicate' });
                  dom.statusLine.textContent = 'Move already received.';
                  refresh();
                } else if (inner.status === 'conflict' || inner.status === 'denied') {
                  settleMove({ id: moveId, status: inner.status });
                  dom.statusLine.textContent = inner.status === 'conflict'
                    ? 'The card changed. Refreshing the board.'
                    : 'The organizer declined this move.';
                  refresh();
                } else stop('Invalid move response.');
                return;
              }
              if (inner.type === 'SPACE_THUMBNAIL' && inner.itemId && inner.dataUrl) {
                state.thumbnails.set(inner.itemId, inner.dataUrl);
                renderCatalog();
              }
            } catch {
              stop('Invalid peer frame.');
            }
          });
        });
      } else if (msg.type === 'SPACE_OFFER' && state.pc && msg.fromPeerId === organizerId) {
        const pc = state.pc;
        await pc.setRemoteDescription({ type: 'offer', sdp: msg.sdp });
        for (const candidate of candidates.splice(0)) await pc.addIceCandidate(candidate);
        await pc.setLocalDescription(await pc.createAnswer());
        const sdp = pc.localDescription.sdp;
        const signature = await signSpaceAnswer(join, challenged, sdp);
        if (state.ws === ws) ws.send(JSON.stringify({
          type: 'SPACE_ANSWER', signature, spaceId: parsed.spaceId, toPeerId: organizerId, sdp,
        }));
      } else if (msg.type === 'SPACE_ICE_CANDIDATE' && state.pc && msg.fromPeerId === organizerId) {
        const { candidate, sdpMid, sdpMLineIndex } = msg;
        const ice = { candidate, sdpMid, sdpMLineIndex };
        if (state.pc.remoteDescription) await state.pc.addIceCandidate(ice);
        else if (candidates.length < 128) candidates.push(ice);
      } else if (msg.type === 'SPACE_ACCESS_DENIED' ||
                 (msg.type === 'SPACE_PEER_REVOKED' && msg.peerId === join?.deviceId)) {
        stop(organizerId ? 'The organizer ended your access.' : 'Access denied. Check the link and code.', 'requester_access_denied');
      } else if (msg.type === 'SPACE_CLOSED' || msg.type === 'SPACE_EXPIRED') {
        stop('This space is closed or expired.', msg.type === 'SPACE_EXPIRED' ? 'space_expired' : 'space_closed');
      } else if (msg.type === 'SPACE_ORGANIZER_STATUS' && !msg.online) {
        stop('The organizer is offline.', 'organizer_offline');
      } else if (msg.type === 'ERROR') {
        const errors = new Map([
          ['RATE_LIMITED', 'Too many attempts. Try again later.'],
          ['SPACE_NOT_FOUND', 'Space not found. Check your link.'],
          ['ORGANIZER_OFFLINE', 'The organizer is offline.'],
          ['SPACE_CLOSED', 'This space has been closed.'],
          ['SPACE_EXPIRED', 'This space has expired.'],
          ['PARTICIPANT_LIMIT_REACHED', 'This space is full.'],
        ]);
        const reasonMap = new Map([
          ['SPACE_CLOSED', 'space_closed'],
          ['SPACE_EXPIRED', 'space_expired'],
        ]);
        stop(errors.get(msg.code) || 'Could not join the space. Check the link and code.', reasonMap.get(msg.code) || 'organizer_offline');
      }
    };
    ws.addEventListener('message', event => {
      receive(event).catch(() => stop('Unable to establish a secure connection.'));
    });
  };

  if (dom.searchInput) {
    dom.searchInput.addEventListener('input', () => {
      state.searchQuery = dom.searchInput.value;
      renderCatalog();
    });
  }
  if (dom.viewListBtn) {
    dom.viewListBtn.addEventListener('click', () => {
      state.viewMode = 'list';
      renderCatalog();
    });
  }
  if (dom.viewBoardBtn) {
    dom.viewBoardBtn.addEventListener('click', () => {
      state.viewMode = 'board';
      renderCatalog();
    });
  }
  if (dom.showAllBtn) {
    dom.showAllBtn.addEventListener('click', () => {
      if (dom.boardContainer) {
        dom.boardContainer.scrollTop = 0;
        dom.boardContainer.scrollLeft = 0;
      }
    });
  }
  if (dom.selectAllBtn) {
    dom.selectAllBtn.addEventListener('click', () => {
      for (const item of filterGuestCatalogItems(visibleItems(), state.searchQuery)) {
        if (item.kind === 'file' && item.availability === 'available') {
          state.selectedIds.add(item.item_id);
        }
      }
      renderCatalog();
    });
  }
  if (dom.clearSelBtn) {
    dom.clearSelBtn.addEventListener('click', () => {
      state.selectedIds.clear();
      renderCatalog();
    });
  }
  if (dom.downloadBtn) {
    dom.downloadBtn.addEventListener('click', () => {
      if (downloadPending) return;
      downloadPending = true;
      void triggerDownloadSelected().catch(() => {
        dom.transferStatus.textContent = 'Download interrupted.';
      }).finally(() => { downloadPending = false; });
    });
  }
  dom.newJoin.hidden = !parsed.ok;
  if (saved) {
    dom.returning.hidden = false;
    dom.resume.textContent = 'Rejoin as ' + saved.displayName;
    dom.resume.addEventListener('click', () => {
      if (state.ws || !saved) return;
      try { connectWebSocketJoin('', '', saved); }
      catch { dom.statusLine.textContent = 'Could not connect to the space.'; }
    });
    dom.forget.addEventListener('click', async () => {
      if (state.ws) return;
      try {
        await forgetDevice(parsed.spaceId);
        saved = null;
        dom.returning.hidden = true;
        if (!parsed.ok) showError('Device forgotten', 'Open a new invitation to join again.');
      } catch { dom.statusLine.textContent = 'Could not forget this device.'; }
    });
  }
  if (dom.joinBtn) {
    dom.joinBtn.addEventListener('click', () => {
      if (state.ws) return;
      const name = dom.joinNameInput.value.trim();
      const pin = dom.pinInput.value;
      if (!name || !/^[0-9]{4}$/.test(pin)) {
        dom.statusLine.textContent = 'Enter your name and a four-digit access code.';
        (name ? dom.pinInput : dom.joinNameInput).focus();
        return;
      }
      dom.pinInput.value = '';
      dom.joinBtn.disabled = true;
      dom.statusLine.textContent = 'Connecting…';
      try {
        connectWebSocketJoin(name, pin, null, dom.remember.checked);
      } catch {
        dom.statusLine.textContent = 'Could not connect to the space.';
        dom.joinBtn.disabled = false;
      }
    });
  }

  if (dom.statusLine) {
    dom.statusLine.textContent = 'Checking room availability…';
  }
  fetch(`/api/v1/spaces/${encodeURIComponent(parsed.spaceId)}/status`, { cache: 'no-store' })
    .then((res) => (res.ok ? res.json() : Promise.reject(new Error(`HTTP ${res.status}`))))
    .then((info) => {
      if (info.state !== 'active') {
        showError(
          'Space unavailable',
          info.state === 'expired'
            ? 'This shared space has expired.'
            : info.state === 'closed'
              ? 'This shared space has been closed by its organizer.'
              : info.state === 'paused' ? 'The organizer paused this space.' : 'Shared space was not found.',
        );
        return;
      }
      if (dom.statusLine) {
        dom.statusLine.textContent = info.organizerOnline
          ? 'Organizer online — ready to join'
          : 'Organizer offline — admission paused';
      }
      if (dom.joinCard) dom.joinCard.hidden = false;
    })
    .catch(() => {
      showError('Unable to reach signaling server', 'Connection error while checking shared space status.');
    });
}

initGuestApp();
