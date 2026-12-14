/**
 * DownDone Stage 7 Web Guest Client.
 * Strict CSP compliant (zero inline scripts/styles, DOM-only text nodes) and STUN-only WebRTC.
 */

import { ZipStreamWriter } from './zip-stream.js';

const SPACE_ID_RE = /^[A-Za-z0-9_-]{8,128}$/;
const INVITE_ID_RE = /^[A-Za-z0-9_-]{4,128}$/;
const SECRET_B64U_RE = /^[A-Za-z0-9_-]{43,128}$/;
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
  if (params.has('secret') || params.has('token')) {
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

async function deriveInviteProof(secretB64, spaceId, inviteId, nonce) {
  const enc = new TextEncoder();
  const data = enc.encode(`downdone-space-invite:${spaceId}:${inviteId}:${nonce}:${secretB64}`);
  const digest = await window.crypto.subtle.digest('SHA-256', data);
  return btoa(String.fromCharCode(...new Uint8Array(digest)))
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');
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

function initGuestApp() {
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

  if (!parsed.ok) {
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
          dom.boardContainer.appendChild(card);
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

  const connectWebSocketJoin = (displayName) => {
    const wsProto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const ws = new WebSocket(`${wsProto}//${window.location.host}/ws/v1/spaces`);
    state.ws = ws;

    ws.addEventListener('message', async (event) => {
      let msg;
      try {
        msg = JSON.parse(String(event.data));
      } catch {
        return;
      }
      if (msg.type === 'CHALLENGE') {
        const proof = await deriveInviteProof(
          parsed.secretB64,
          parsed.spaceId,
          parsed.inviteId,
          msg.nonce,
        );
        ws.send(
          JSON.stringify({
            type: 'SPACE_JOIN',
            spaceId: parsed.spaceId,
            inviteId: parsed.inviteId,
            displayName,
            proof,
          }),
        );
      } else if (msg.type === 'SPACE_JOIN_PENDING') {
        if (dom.statusLine) dom.statusLine.textContent = 'Waiting for organizer approval…';
        if (dom.joinBtn) dom.joinBtn.disabled = true;
      } else if (msg.type === 'SPACE_ADMITTED') {
        if (dom.joinCard) dom.joinCard.hidden = true;
        if (dom.catalogCard) dom.catalogCard.hidden = false;
        if (dom.roleBadge) {
          dom.roleBadge.hidden = false;
          dom.roleBadge.textContent = msg.role === 'member' ? 'Member' : 'Viewer';
        }
        if (dom.statusLine) dom.statusLine.textContent = 'Admitted — establishing P2P connection…';
        const rtcConfig = { iceServers: [{ urls: 'stun:stun.l.google.com:19302' }] };
        if (!isStunOnlyIceConfig(rtcConfig)) {
          showError('Security check failed', 'Only STUN ICE configuration is allowed.');
          return;
        }
        const pc = new RTCPeerConnection(rtcConfig);
        state.pc = pc;
        pc.addEventListener('icecandidate', (ev) => {
          if (ev.candidate) {
            ws.send(
              JSON.stringify({
                type: 'SPACE_ICE_CANDIDATE',
                spaceId: parsed.spaceId,
                targetPeerId: msg.organizerPeerId || 'host',
                candidate: ev.candidate,
              }),
            );
          }
        });
        pc.addEventListener('datachannel', (ev) => {
          const dc = ev.channel;
          state.dc = dc;
          dc.addEventListener('open', () => {
            if (dom.statusLine) dom.statusLine.textContent = 'Connected to Space (E2E P2P)';
            dc.send(JSON.stringify({ type: 'SPACE_SYNC_REQUEST' }));
          });
          dc.addEventListener('message', (dcEv) => {
            try {
              const inner = JSON.parse(String(dcEv.data));
              if (inner.type === 'SPACE_CATALOG_SNAPSHOT' && Array.isArray(inner.items)) {
                state.items = inner.items;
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
      } else if (msg.type === 'SPACE_OFFER' && state.pc) {
        await state.pc.setRemoteDescription(msg.offer);
        const answer = await state.pc.createAnswer();
        await state.pc.setLocalDescription(answer);
        ws.send(
          JSON.stringify({
            type: 'SPACE_ANSWER',
            spaceId: parsed.spaceId,
            targetPeerId: msg.fromPeerId || 'host',
            answer,
          }),
        );
      } else if (msg.type === 'SPACE_ICE_CANDIDATE' && state.pc && msg.candidate) {
        await state.pc.addIceCandidate(msg.candidate);
      } else if (msg.type === 'SPACE_ACCESS_DENIED' || msg.type === 'SPACE_PEER_REVOKED') {
        showError('Access revoked', 'The organizer ended your access to this Shared Space.');
      } else if (msg.type === 'SPACE_CLOSED' || msg.type === 'SPACE_EXPIRED') {
        showError('Space unavailable', 'This Shared Space is closed or expired.');
      }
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
      void triggerDownloadSelected();
    });
  }
  if (dom.joinBtn) {
    dom.joinBtn.addEventListener('click', () => {
      const name = (dom.joinNameInput?.value || '').trim() || 'Browser Guest';
      connectWebSocketJoin(name);
    });
  }

  if (dom.statusLine) {
    dom.statusLine.textContent = 'Invite verified locally. Checking room availability…';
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
              : 'Shared space was not found.',
        );
        return;
      }
      if (dom.statusLine) {
        dom.statusLine.textContent = info.organizerOnline
          ? 'Organizer online — ready to request access'
          : 'Organizer offline — admission paused';
      }
      if (dom.joinCard) dom.joinCard.hidden = false;
    })
    .catch(() => {
      showError('Unable to reach signaling server', 'Connection error while checking shared space status.');
    });
}

initGuestApp();
