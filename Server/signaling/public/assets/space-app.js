/**
 * DownDone Stage 7 Web Guest Client.
 * Strict CSP compliant (zero inline scripts/styles, DOM-only text nodes) and STUN-only WebRTC.
 */

import { buildSpaceMove, canMoveCard, signSpaceAnswer, buildSpaceJoin, buildSpaceResume, rememberDevice, loadDevice, forgetDevice } from './space-join.js';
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
    selectedIds: new Set(),
    thumbnails: new Map(),
    ws: null,
    pc: null,
    dc: null,
    pendingFileResolvers: new Map(),
    role: 'viewer',
    move: null,
  };

  const renderCatalog = () => {
    const filtered = filterGuestCatalogItems(state.items, state.searchQuery);
    const summary = computeGuestSelectionSummary(state.items, state.selectedIds);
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

  const triggerDownloadSelected = async () => {
    const selectedFiles = state.items.filter(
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

    const requestFileBytes = (itemId) =>
      new Promise((resolve, reject) => {
        state.pendingFileResolvers.set(itemId, { resolve, reject });
        state.dc.send(JSON.stringify({ type: 'SPACE_REQUEST_FILE', itemId }));
      });

    if (dom.transferStatus) {
      dom.transferStatus.hidden = false;
      dom.transferStatus.textContent = `Downloading ${selectedFiles.length} item(s)…`;
    }

    if (selectedFiles.length === 1) {
      const single = selectedFiles[0];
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
        await writer.writeChunk(new Uint8Array(bytes));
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
    const candidates = [];
    const stop = (detail) => {
      if (state.ws !== ws) return;
      clearTimeout(timer);
      clearTimeout(moveTimeout);
      state.move = null;
      state.ws = null;
      ws.close();
      state.dc?.close();
      state.pc?.close();
      state.dc = state.pc = null;
      for (const pending of state.pendingFileResolvers.values()) pending.reject(new Error('Disconnected'));
      state.pendingFileResolvers.clear();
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
        stop('The organizer paused this space.');
      } else if (msg.type === 'SPACE_SAVED') {
        stop('This board was saved. Ask the organizer for a new invitation.');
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
          if (dc.label !== 'downdone-space-v1' || state.dc) { dc.close(); return; }
          state.dc = dc;
          dc.binaryType = 'arraybuffer';
          let pending = [], revision, expected = 0;
          let committed = -1n, wanted = -1n, awaiting = false, bytes = 0;
          const refresh = () => {
            if (awaiting) return;
            awaiting = true;
            clearTimeout(timer);
            timer = setTimeout(() => stop('Catalog timed out.'), 30000);
            dc.send(new TextEncoder().encode(JSON.stringify({ type: 'SPACE_SYNC_REQUEST' })));
          };
          state.move = async (item, x, y) => {
            if (state.ws !== ws || dc.readyState !== 'open' || movePending || awaiting ||
                !state.items.includes(item) || !canMoveCard(state.role, item)) return;
            movePending = {};
            try {
              const { id, frame } = await buildSpaceMove(join, state.role, item, x, y);
              if (state.ws !== ws) return;
              if (awaiting || !state.items.includes(item)) {
                movePending = null;
                dom.statusLine.textContent = 'The card changed. Try moving it again.';
                return;
              }
              movePending.id = id;
              dc.send(frame);
              dom.statusLine.textContent = 'Waiting for the organizer to confirm the move…';
              moveTimeout = setTimeout(() => {
                movePending = null;
                if (state.ws !== ws) return;
                dom.statusLine.textContent = 'Move not confirmed. Refreshing the board.';
                refresh();
              }, 10000);
            } catch {
              movePending = null;
              if (state.ws === ws) dom.statusLine.textContent = 'Could not send the move.';
            }
          };
          dc.addEventListener('close', () => {
            if (state.ws === ws) stop('Catalog connection closed.');
          });
          dc.addEventListener('open', () => {
            if (state.ws !== ws) return;
            clearTimeout(timer);
            if (dom.statusLine) dom.statusLine.textContent = 'Connected to space';
            refresh();
          });
          dc.addEventListener('message', (dcEv) => {
            try {
              if (state.ws !== ws) return;
              if (!(dcEv.data instanceof ArrayBuffer) || dcEv.data.byteLength > 262144) return stop('Invalid frame.');
              const inner = JSON.parse(new TextDecoder().decode(dcEv.data));
              if (inner.type === 'SPACE_MOVE_RESULT') {
                if (!movePending?.id || inner.id !== movePending.id) return;
                clearTimeout(moveTimeout);
                movePending = null;
                if (inner.status === 'applied') {
                  dom.statusLine.textContent = 'Move confirmed.';
                } else if (inner.status === 'duplicate') {
                  dom.statusLine.textContent = 'Move already received.';
                  refresh();
                } else if (inner.status === 'conflict' || inner.status === 'denied') {
                  dom.statusLine.textContent = inner.status === 'conflict'
                    ? 'The card changed. Refreshing the board.'
                    : 'The organizer declined this move.';
                  refresh();
                } else stop('Invalid move response.');
                return;
              }
              if (inner.type === 'SPACE_CATALOG_CHANGED' || inner.type === 'SPACE_CATALOG_SNAPSHOT') {
                if (typeof inner.revision !== 'string' || !/^(0|[1-9]\d{0,19})$/.test(inner.revision) ||
                    BigInt(inner.revision) > 18446744073709551615n) return stop('Invalid revision.');
                if (inner.type === 'SPACE_CATALOG_CHANGED') {
                  if (BigInt(inner.revision) > wanted) wanted = BigInt(inner.revision);
                  if (!awaiting && inner.base === String(committed) &&
                      BigInt(inner.revision) === committed + 1n && typeof inner.replacement?.item_id === 'string') {
                    const index = state.items.findIndex(item => item.item_id === inner.replacement.item_id);
                    if (index >= 0) {
                      state.items[index] = inner.replacement;
                      committed = BigInt(inner.revision);
                      renderCatalog();
                      return;
                    }
                  }
                  if (wanted > committed) refresh();
                  return;
                }
                bytes += dcEv.data.byteLength;
                if (!awaiting || BigInt(inner.revision) < committed || bytes > 64 * 1024 * 1024)
                  return stop('Invalid catalog.');
              }
              if (inner.type === 'SPACE_CATALOG_SNAPSHOT' && Array.isArray(inner.items)) {
                if (inner.offset === 0) {
                  pending = [];
                  expected = 0;
                  revision = inner.revision;
                }
                if (inner.offset !== expected || typeof revision !== 'string' || inner.revision !== revision ||
                    inner.items.length > 250 || pending.length + inner.items.length > 20000) {
                  return stop('Invalid catalog page.');
                }
                pending.push(...inner.items);
                if (inner.next !== undefined) {
                  if (!Number.isSafeInteger(inner.next) || inner.next <= expected || inner.next > 20000) {
                    return stop('Invalid catalog offset.');
                  }
                  expected = inner.next;
                  dc.send(new TextEncoder().encode(JSON.stringify({ type: 'SPACE_SYNC_REQUEST', revision, offset: expected })));
                  return;
                }
                awaiting = false;
                if (BigInt(revision) < wanted) { refresh(); return; }
                clearTimeout(timer);
                committed = BigInt(revision);
                bytes = 0;
                state.items = pending;
                pending = [];
                expected = 0;
                if (inner.space?.title && dom.heading) dom.heading.textContent = inner.space.title;
                if (inner.space?.preferred_view === 'board') state.viewMode = 'board';
                renderCatalog();
              } else if (inner.type === 'SPACE_THUMBNAIL' && inner.itemId && inner.dataUrl) {
                state.thumbnails.set(inner.itemId, inner.dataUrl);
                renderCatalog();
              } else if (inner.type === 'SPACE_FILE_BYTES' && inner.itemId && inner.base64) {
                const resolver = state.pendingFileResolvers.get(inner.itemId);
                if (resolver) {
                  state.pendingFileResolvers.delete(inner.itemId);
                  const bin = atob(inner.base64);
                  const arr = new Uint8Array(bin.length);
                  for (let i = 0; i < bin.length; i += 1) arr[i] = bin.charCodeAt(i);
                  resolver.resolve(arr);
                }
              }
            } catch {
              // Ignore malformed peer frame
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
        stop(organizerId ? 'The organizer ended your access.' : 'Access denied. Check the link and code.');
      } else if (msg.type === 'SPACE_CLOSED' || msg.type === 'SPACE_EXPIRED') {
        stop('This space is closed or expired.');
      } else if (msg.type === 'SPACE_ORGANIZER_STATUS' && !msg.online) {
        stop('The organizer is offline.');
      } else if (msg.type === 'ERROR') {
        const errors = new Map([
          ['RATE_LIMITED', 'Too many attempts. Try again later.'],
          ['SPACE_NOT_FOUND', 'Space not found. Check your link.'],
          ['ORGANIZER_OFFLINE', 'The organizer is offline.'],
          ['SPACE_CLOSED', 'This space has been closed.'],
          ['SPACE_EXPIRED', 'This space has expired.'],
          ['PARTICIPANT_LIMIT_REACHED', 'This space is full.'],
        ]);
        stop(errors.get(msg.code) || 'Could not join the space. Check the link and code.');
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
      for (const item of filterGuestCatalogItems(state.items, state.searchQuery)) {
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
      void triggerDownloadSelected().catch(() => {
        dom.transferStatus.textContent = 'Download interrupted.';
      });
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
