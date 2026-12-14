import { useCallback, useEffect, useRef, useState } from 'react';
import { open } from '@tauri-apps/plugin-dialog';
import {
  Copy,
  File,
  Folder,
  Link,
  Maximize2,
  Plus,
  RefreshCw,
  StickyNote,
  ZoomIn,
  ZoomOut,
} from 'lucide-react';
import { api } from '../api/tauri';
import { formatBytes } from '../utils/format';
import {
  availabilityBadgeMeta,
  clampBoardZoom,
  computeShowAllViewport,
  defaultBoardPosition,
  isSafeSpaceLinkUrl,
  ORGANIZER_DEPENDENCY_NOTICE,
} from '../utils/sharedSpaces';
import type {
  SharedSpaceDetailDto,
  SharedSpaceItemDto,
  SharedSpaceSortOrder,
  SharedSpaceThumbnailDto,
} from '../types/ipc';

export interface SharedSpacesPanelProps {
  onError: (e: unknown) => void;
}

export function SharedSpacesPanel({ onError }: SharedSpacesPanelProps) {
  const [spaces, setSpaces] = useState<Awaited<ReturnType<typeof api.spacesList>>>([]);
  const [selectedSpaceId, setSelectedSpaceId] = useState<string | null>(null);
  const [detail, setDetail] = useState<SharedSpaceDetailDto | null>(null);
  const [parentFolderId, setParentFolderId] = useState<string | null>(null);
  const [searchQuery, setSearchQuery] = useState('');
  const [sortOrder, setSortOrder] = useState<SharedSpaceSortOrder>('name');
  const [creating, setCreating] = useState(false);
  const [newTitle, setNewTitle] = useState('');
  const [newMode, setNewMode] = useState<'folder' | 'board'>('folder');
  const [statusMessage, setStatusMessage] = useState<string | null>(null);

  const [noteComposerOpen, setNoteComposerOpen] = useState(false);
  const [editingNoteId, setEditingNoteId] = useState<string | null>(null);
  const [noteTitle, setNoteTitle] = useState('');
  const [noteText, setNoteText] = useState('');

  const [linkComposerOpen, setLinkComposerOpen] = useState(false);
  const [linkTitle, setLinkTitle] = useState('');
  const [linkUrl, setLinkUrl] = useState('https://');

  const [boardZoom, setBoardZoom] = useState(1);
  const [boardPan, setBoardPan] = useState({ x: 0, y: 0 });
  const [dragState, setDragState] = useState<{
    itemId: string;
    startClientX: number;
    startClientY: number;
    origX: number;
    origY: number;
    dx: number;
    dy: number;
  } | null>(null);
  const [thumbs, setThumbs] = useState<Record<string, SharedSpaceThumbnailDto>>({});
  const [showParticipants, setShowParticipants] = useState(false);
  const [confirmSaveSpace, setConfirmSaveSpace] = useState(false);
  const [confirmCloseSpace, setConfirmCloseSpace] = useState(false);
  const canvasRef = useRef<HTMLDivElement | null>(null);

  const loadList = useCallback(async () => {
    const list = await api.spacesList();
    setSpaces(list);
    setSelectedSpaceId((prev) =>
      prev && list.some((s) => s.spaceId === prev) ? prev : (list[0]?.spaceId ?? null),
    );
  }, []);

  const loadDetail = useCallback(
    async (spaceId: string) => {
      const next = await api.spacesGetDetail(spaceId, parentFolderId, searchQuery, sortOrder, true);
      setDetail(next);
    },
    [parentFolderId, searchQuery, sortOrder],
  );

  useEffect(() => {
    void loadList().catch(onError);
  }, [loadList, onError]);

  useEffect(() => {
    if (!selectedSpaceId) {
      setDetail(null);
      return;
    }
    void loadDetail(selectedSpaceId).catch(onError);
  }, [selectedSpaceId, loadDetail, onError]);

  useEffect(() => {
    if (!detail) return;
    const spaceId = detail.summary.spaceId;
    for (const item of detail.items) {
      if (
        item.kind === 'file' &&
        item.mimeType?.startsWith('image/') &&
        item.availability === 'available' &&
        !thumbs[item.itemId]
      ) {
        void api
          .spacesGetItemThumbnail(spaceId, item.itemId)
          .then((thumb) => {
            if (thumb) {
              setThumbs((prev) => ({ ...prev, [item.itemId]: thumb }));
            }
          })
          .catch(() => {});
      }
    }
  }, [detail, thumbs]);

  const handleCreate = async () => {
    const trimmed = newTitle.trim();
    if (!trimmed) return;
    try {
      const created = await api.spacesCreate(trimmed, newMode, newMode === 'board' ? 86400 : null);
      setNewTitle('');
      setCreating(false);
      setParentFolderId(null);
      setSelectedSpaceId(created.summary.spaceId);
      setDetail(created);
      await loadList();
    } catch (e) {
      onError(e);
    }
  };

  const handlePublish = async (directory: boolean) => {
    if (!selectedSpaceId) return;
    const picked = await open({ multiple: true, directory });
    if (!picked) return;
    const paths = Array.isArray(picked) ? picked : [picked];
    if (!paths.length) return;
    try {
      const updated = await api.spacesPublishPaths(selectedSpaceId, paths, parentFolderId);
      setDetail(updated);
      await loadList();
    } catch (e) {
      onError(e);
    }
  };

  const handleRelink = async (itemId: string) => {
    if (!selectedSpaceId) return;
    const picked = await open({ multiple: false, directory: false });
    if (!picked || Array.isArray(picked)) return;
    try {
      const res = await api.spacesRelinkItem(selectedSpaceId, itemId, picked);
      setStatusMessage(
        res.outcome === 'restored'
          ? 'File binding restored.'
          : 'Selected file has different content; confirm publishing a new version.',
      );
      await loadDetail(selectedSpaceId);
    } catch (e) {
      onError(e);
    }
  };

  const handleSaveNote = async () => {
    if (!selectedSpaceId) return;
    try {
      if (editingNoteId) {
        const next = await api.spacesUpdateNote(selectedSpaceId, editingNoteId, noteText);
        setDetail(next);
      } else {
        const next = await api.spacesCreateNote(
          selectedSpaceId,
          noteTitle,
          noteText,
          parentFolderId,
        );
        setDetail(next);
      }
      setNoteComposerOpen(false);
      setEditingNoteId(null);
      setNoteTitle('');
      setNoteText('');
    } catch (e) {
      onError(e);
    }
  };

  const handleCreateLink = async () => {
    if (!selectedSpaceId) return;
    if (!isSafeSpaceLinkUrl(linkUrl)) {
      onError(new Error('Only http:// and https:// URLs are allowed in Shared Spaces.'));
      return;
    }
    try {
      const next = await api.spacesCreateLink(selectedSpaceId, linkTitle, linkUrl, parentFolderId);
      setDetail(next);
      setLinkComposerOpen(false);
      setLinkTitle('');
      setLinkUrl('https://');
    } catch (e) {
      onError(e);
    }
  };

  const handleShowAll = () => {
    if (!detail) return;
    const w = canvasRef.current?.clientWidth || 760;
    const h = canvasRef.current?.clientHeight || 380;
    const fit = computeShowAllViewport(detail.items, w, h);
    setBoardZoom(fit.zoom);
    setBoardPan({ x: fit.panX, y: fit.panY });
  };

  const renderSafeLinkButton = (item: SharedSpaceItemDto) => {
    if (!item.linkUrl || !isSafeSpaceLinkUrl(item.linkUrl)) return null;
    return (
      <button
        type="button"
        className="text-button"
        onClick={() => void api.openUrl(item.linkUrl!).catch(onError)}
      >
        {item.linkUrl}
      </button>
    );
  };

  return (
    <div className="spaces-panel">
      <section className="bento-card share-panel" aria-label="Shared Spaces">
        <div className="share-section-heading">
          <div>
            <h2>Spaces</h2>
            <p className="muted">{ORGANIZER_DEPENDENCY_NOTICE}</p>
          </div>
          <div className="share-row-actions">
            {spaces.length > 0 && (
              <select
                aria-label="Select Space"
                value={selectedSpaceId ?? ''}
                onChange={(e) => {
                  setParentFolderId(null);
                  setSelectedSpaceId(e.target.value);
                }}
              >
                {spaces.map((s) => (
                  <option key={s.spaceId} value={s.spaceId}>
                    {s.title}
                  </option>
                ))}
              </select>
            )}
            <button type="button" onClick={() => setCreating((v) => !v)}>
              <Plus size={14} aria-hidden="true" /> New Space
            </button>
          </div>
        </div>

        {creating && (
          <div className="space-create-box">
            <input
              type="text"
              placeholder="Space title"
              value={newTitle}
              onChange={(e) => setNewTitle(e.target.value)}
            />
            <div className="share-row-actions">
              <label>
                <input
                  type="radio"
                  name="space-mode"
                  checked={newMode === 'folder'}
                  onChange={() => setNewMode('folder')}
                />{' '}
                Shared Folder (Persistent)
              </label>
              <label>
                <input
                  type="radio"
                  name="space-mode"
                  checked={newMode === 'board'}
                  onChange={() => setNewMode('board')}
                />{' '}
                Workstation Board (24h)
              </label>
              <button type="button" onClick={() => void handleCreate()}>
                Create
              </button>
            </div>
          </div>
        )}

        {statusMessage && <p className="muted">{statusMessage}</p>}
      </section>

      {detail && (
        <section className="bento-card share-panel" aria-label={detail.summary.title}>
          <div className="share-section-heading">
            <div>
              <h2>{detail.summary.title}</h2>
              <small className="muted">
                {detail.summary.mode === 'folder' ? 'Persistent Folder' : 'Temporary Board'} ·{' '}
                {detail.summary.state}
              </small>
            </div>
            <div className="share-row-actions">
              <button
                type="button"
                onClick={() =>
                  void api
                    .spacesSetViewMode(
                      detail.summary.spaceId,
                      detail.summary.preferredView === 'list' ? 'board' : 'list',
                    )
                    .then(setDetail)
                    .catch(onError)
                }
              >
                View: {detail.summary.preferredView === 'list' ? 'List' : 'Board'}
              </button>
              <button type="button" onClick={() => void handlePublish(false)}>
                Add Files
              </button>
              <button type="button" onClick={() => void handlePublish(true)}>
                Add Folder
              </button>
              <button
                type="button"
                onClick={() => {
                  setEditingNoteId(null);
                  setNoteTitle('');
                  setNoteText('');
                  setNoteComposerOpen((v) => !v);
                  setLinkComposerOpen(false);
                }}
              >
                + Note
              </button>
              <button
                type="button"
                onClick={() => {
                  setLinkTitle('');
                  setLinkUrl('https://');
                  setLinkComposerOpen((v) => !v);
                  setNoteComposerOpen(false);
                }}
              >
                + Link
              </button>
              <button
                type="button"
                onClick={() => void loadDetail(detail.summary.spaceId).catch(onError)}
              >
                <RefreshCw size={14} aria-hidden="true" /> Recheck
              </button>
              {detail.summary.activeInviteUrl && (
                <button
                  type="button"
                  onClick={() => {
                    void navigator.clipboard.writeText(detail.summary.activeInviteUrl!);
                    setStatusMessage('Invite link copied.');
                  }}
                >
                  <Copy size={14} aria-hidden="true" /> Copy Invite
                </button>
              )}
              <button
                type="button"
                onClick={() =>
                  void api
                    .spacesRotateInvite(detail.summary.spaceId)
                    .then((next) => {
                      setDetail(next);
                      setStatusMessage('Previous invite revoked and rotated.');
                    })
                    .catch(onError)
                }
              >
                Rotate Invite
              </button>
              <button type="button" onClick={() => setShowParticipants((v) => !v)}>
                Participants (
                {detail.members.filter((m) => m.status === 'pending').length} pending)
              </button>
              {detail.summary.mode === 'board' && detail.summary.state === 'active' && (
                <button
                  type="button"
                  onClick={() => {
                    setConfirmSaveSpace((v) => !v);
                    setConfirmCloseSpace(false);
                  }}
                >
                  Save Space
                </button>
              )}
              {detail.summary.state === 'active' && (
                <button
                  type="button"
                  onClick={() => {
                    setConfirmCloseSpace((v) => !v);
                    setConfirmSaveSpace(false);
                  }}
                >
                  Close for All
                </button>
              )}
            </div>
          </div>

          {confirmSaveSpace && (
            <div className="space-create-box">
              <small className="muted">
                Convert temporary board into a persistent Shared Folder, drop temporary invites and
                browser guest sessions, and keep approved permanent members?
              </small>
              <div className="share-row-actions">
                <button type="button" onClick={() => setConfirmSaveSpace(false)}>
                  Cancel
                </button>
                <button
                  type="button"
                  onClick={() =>
                    void api
                      .spacesSaveSpace(detail.summary.spaceId)
                      .then((next) => {
                        setDetail(next);
                        setConfirmSaveSpace(false);
                        setStatusMessage(
                          'Space saved as persistent Shared Folder. Temporary invites dropped.',
                        );
                        return loadList();
                      })
                      .catch(onError)
                  }
                >
                  Confirm Save Space
                </button>
              </div>
            </div>
          )}

          {confirmCloseSpace && (
            <div className="space-create-box">
              <small className="muted">
                Close this Shared Space for all participants? Invite links and shared catalog access
                stop immediately; your local original files and downloads remain untouched.
              </small>
              <div className="share-row-actions">
                <button type="button" onClick={() => setConfirmCloseSpace(false)}>
                  Cancel
                </button>
                <button
                  type="button"
                  onClick={() =>
                    void api
                      .spacesCloseSpace(detail.summary.spaceId, 'Organizer closed space')
                      .then(() => {
                        setConfirmCloseSpace(false);
                        setDetail(null);
                        setSelectedSpaceId(null);
                        setStatusMessage(
                          'Space closed for all participants. Local originals and downloads kept intact.',
                        );
                        return loadList();
                      })
                      .catch(onError)
                  }
                >
                  Confirm Close for All
                </button>
              </div>
            </div>
          )}

          {showParticipants && (
            <div className="space-create-box">
              <strong>Participants</strong>
              <ul className="share-rows">
                {detail.members.map((m) => (
                  <li className="share-row" key={m.deviceId}>
                    <div className="share-row-copy">
                      <strong>{m.displayName}</strong>
                      <small className="muted">
                        {m.role} · {m.status}
                        {m.isTemporaryGuest ? ' · Guest' : ''}
                      </small>
                    </div>
                    {m.status === 'pending' ? (
                      <>
                        <button
                          type="button"
                          onClick={() =>
                            void api
                              .spacesApproveMember(detail.summary.spaceId, m.deviceId, 'viewer')
                              .then(setDetail)
                              .catch(onError)
                          }
                        >
                          Approve (Viewer)
                        </button>
                        <button
                          type="button"
                          onClick={() =>
                            void api
                              .spacesApproveMember(detail.summary.spaceId, m.deviceId, 'member')
                              .then(setDetail)
                              .catch(onError)
                          }
                        >
                          Approve (Member)
                        </button>
                        <button
                          type="button"
                          onClick={() =>
                            void api
                              .spacesRevokeMember(detail.summary.spaceId, m.deviceId)
                              .then(setDetail)
                              .catch(onError)
                          }
                        >
                          Deny
                        </button>
                      </>
                    ) : (
                      m.deviceId !== detail.summary.organizerDeviceId &&
                      m.status === 'approved' && (
                        <>
                          <select
                            aria-label={`Role for ${m.displayName}`}
                            value={m.role}
                            onChange={(e) =>
                              void api
                                .spacesChangeMemberRole(
                                  detail.summary.spaceId,
                                  m.deviceId,
                                  e.target.value as 'member' | 'viewer',
                                )
                                .then(setDetail)
                                .catch(onError)
                            }
                          >
                            <option value="member">Member</option>
                            <option value="viewer">Viewer</option>
                          </select>
                          <button
                            type="button"
                            onClick={() =>
                              void api
                                .spacesRevokeMember(detail.summary.spaceId, m.deviceId)
                                .then(setDetail)
                                .catch(onError)
                            }
                          >
                            Revoke
                          </button>
                        </>
                      )
                    )}
                  </li>
                ))}
              </ul>
            </div>
          )}

          {noteComposerOpen && (
            <div className="space-create-box">
              <small className="muted">
                Space notes belong only to this Shared Space and stay separate from Quick Notes.
              </small>
              <input
                type="text"
                placeholder="Note title"
                value={noteTitle}
                disabled={Boolean(editingNoteId)}
                onChange={(e) => setNoteTitle(e.target.value)}
              />
              <textarea
                rows={4}
                placeholder="Write a plain-text note…"
                value={noteText}
                onChange={(e) => setNoteText(e.target.value)}
              />
              <div className="share-row-actions">
                <button type="button" onClick={() => setNoteComposerOpen(false)}>
                  Cancel
                </button>
                <button
                  type="button"
                  disabled={!noteTitle.trim()}
                  onClick={() => void handleSaveNote()}
                >
                  Save Note
                </button>
              </div>
            </div>
          )}

          {linkComposerOpen && (
            <div className="space-create-box">
              <input
                type="text"
                placeholder="Title (optional)"
                value={linkTitle}
                onChange={(e) => setLinkTitle(e.target.value)}
              />
              <input
                type="url"
                placeholder="https://example.com"
                value={linkUrl}
                onChange={(e) => setLinkUrl(e.target.value)}
              />
              <div className="share-row-actions">
                <button type="button" onClick={() => setLinkComposerOpen(false)}>
                  Cancel
                </button>
                <button
                  type="button"
                  disabled={!isSafeSpaceLinkUrl(linkUrl)}
                  onClick={() => void handleCreateLink()}
                >
                  Add Safe Link
                </button>
              </div>
            </div>
          )}

          <div className="share-row-actions">
            {parentFolderId && (
              <button type="button" onClick={() => setParentFolderId(null)}>
                Root
              </button>
            )}
            <input
              type="search"
              placeholder="Filter files and items"
              value={searchQuery}
              onChange={(e) => setSearchQuery(e.target.value)}
            />
            <select
              aria-label="Sort order"
              value={sortOrder}
              onChange={(e) => setSortOrder(e.target.value as SharedSpaceSortOrder)}
            >
              <option value="name">Name</option>
              <option value="size">Size</option>
              <option value="updated_at">Updated</option>
              <option value="owner">Owner</option>
            </select>
          </div>

          {detail.items.length === 0 ? (
            <p className="muted">No published items yet.</p>
          ) : detail.summary.preferredView === 'board' ? (
            <div className="space-board-wrap">
              <div className="share-row-actions">
                <button
                  type="button"
                  aria-label="Zoom out"
                  onClick={() => setBoardZoom((z) => clampBoardZoom(z - 0.15))}
                >
                  <ZoomOut size={14} aria-hidden="true" />
                </button>
                <span className="muted">{Math.round(boardZoom * 100)}%</span>
                <button
                  type="button"
                  aria-label="Zoom in"
                  onClick={() => setBoardZoom((z) => clampBoardZoom(z + 0.15))}
                >
                  <ZoomIn size={14} aria-hidden="true" />
                </button>
                <button type="button" onClick={handleShowAll}>
                  <Maximize2 size={14} aria-hidden="true" /> Show All
                </button>
              </div>

              <div
                ref={canvasRef}
                className="space-board-canvas"
                onPointerMove={(e) => {
                  if (!dragState) return;
                  setDragState({
                    ...dragState,
                    dx: e.clientX - dragState.startClientX,
                    dy: e.clientY - dragState.startClientY,
                  });
                }}
                onPointerUp={() => {
                  if (!dragState) return;
                  const nextX = dragState.origX + dragState.dx / boardZoom;
                  const nextY = dragState.origY + dragState.dy / boardZoom;
                  const movedId = dragState.itemId;
                  setDragState(null);
                  void api
                    .spacesMoveBoardItem(detail.summary.spaceId, movedId, nextX, nextY)
                    .then(setDetail)
                    .catch(onError);
                }}
              >
                {detail.items.map((item, idx) => {
                  const fallback = defaultBoardPosition(idx);
                  const baseX = item.boardX ?? fallback.x;
                  const baseY = item.boardY ?? fallback.y;
                  const baseW = item.boardWidth ?? fallback.width;
                  const baseH = item.boardHeight ?? fallback.height;
                  const activeDrag = dragState?.itemId === item.itemId ? dragState : null;
                  const left = baseX * boardZoom + boardPan.x + (activeDrag?.dx ?? 0);
                  const top = baseY * boardZoom + boardPan.y + (activeDrag?.dy ?? 0);
                  const badge = availabilityBadgeMeta(item.availability);
                  const thumb = thumbs[item.itemId];

                  return (
                    <article
                      key={item.itemId}
                      className="space-board-card"
                      style={{
                        left: `${left}px`,
                        top: `${top}px`,
                        width: `${Math.max(160, baseW * boardZoom)}px`,
                        minHeight: `${Math.max(100, baseH * boardZoom)}px`,
                        zIndex: item.boardZIndex ?? fallback.zIndex,
                      }}
                      onPointerDown={(e) => {
                        if ((e.target as HTMLElement).closest('button, a, input, textarea')) return;
                        setDragState({
                          itemId: item.itemId,
                          startClientX: e.clientX,
                          startClientY: e.clientY,
                          origX: baseX,
                          origY: baseY,
                          dx: 0,
                          dy: 0,
                        });
                      }}
                    >
                      <div className="space-board-card-head">
                        <strong>{item.title}</strong>
                        <span className="badge">{badge.labelKey}</span>
                      </div>
                      {thumb && (
                        <img
                          className="space-board-thumb"
                          src={thumb.dataUrl}
                          alt={item.title}
                        />
                      )}
                      {item.noteText != null && (
                        <p className="space-board-note">{item.noteText}</p>
                      )}
                      {renderSafeLinkButton(item)}
                      <small className="muted">
                        {item.ownerDisplayName}
                        {item.sizeBytes != null ? ` · ${formatBytes(item.sizeBytes)}` : ''}
                      </small>
                      {item.kind === 'note' && (
                        <button
                          type="button"
                          onClick={() => {
                            setEditingNoteId(item.itemId);
                            setNoteTitle(item.title);
                            setNoteText(item.noteText ?? '');
                            setNoteComposerOpen(true);
                          }}
                        >
                          Edit Note
                        </button>
                      )}
                    </article>
                  );
                })}
              </div>
            </div>
          ) : (
            <ul className="share-rows">
              {detail.items.map((item) => {
                const badge = availabilityBadgeMeta(item.availability);
                const Icon =
                  item.kind === 'folder'
                    ? Folder
                    : item.kind === 'note'
                      ? StickyNote
                      : item.kind === 'link'
                        ? Link
                        : File;
                return (
                  <li className="share-row" key={item.itemId}>
                    <Icon size={17} className="muted" aria-hidden="true" />
                    <div className="share-row-copy">
                      <strong>{item.title}</strong>
                      {item.noteText && <p className="muted">{item.noteText}</p>}
                      {renderSafeLinkButton(item)}
                      <small className="muted">
                        {item.ownerDisplayName}
                        {item.sizeBytes != null ? ` · ${formatBytes(item.sizeBytes)}` : ''}
                      </small>
                    </div>
                    <span className="badge">{badge.labelKey}</span>
                    {item.kind === 'note' && (
                      <button
                        type="button"
                        onClick={() => {
                          setEditingNoteId(item.itemId);
                          setNoteTitle(item.title);
                          setNoteText(item.noteText ?? '');
                          setNoteComposerOpen(true);
                        }}
                      >
                        Edit
                      </button>
                    )}
                    {item.kind === 'folder' && (
                      <button type="button" onClick={() => setParentFolderId(item.itemId)}>
                        Open
                      </button>
                    )}
                    {badge.canRelink && (
                      <button type="button" onClick={() => void handleRelink(item.itemId)}>
                        Relink
                      </button>
                    )}
                    <button
                      type="button"
                      onClick={() =>
                        void api
                          .spacesUnpublishItem(detail.summary.spaceId, item.itemId)
                          .then(setDetail)
                          .catch(onError)
                      }
                    >
                      Unpublish
                    </button>
                  </li>
                );
              })}
            </ul>
          )}
        </section>
      )}
    </div>
  );
}
