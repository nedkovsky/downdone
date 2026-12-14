import { useCallback, useEffect, useState } from 'react';
import { open } from '@tauri-apps/plugin-dialog';
import { Copy, File, Folder, Link, Plus, RefreshCw, StickyNote } from 'lucide-react';
import { api } from '../api/tauri';
import { formatBytes } from '../utils/format';
import { availabilityBadgeMeta, ORGANIZER_DEPENDENCY_NOTICE } from '../utils/sharedSpaces';
import type {
  SharedSpaceDetailDto,
  SharedSpaceSortOrder,
  SharedSpaceSummaryDto,
} from '../types/ipc';

export interface SharedSpacesPanelProps {
  onError: (e: unknown) => void;
}

export function SharedSpacesPanel({ onError }: SharedSpacesPanelProps) {
  const [spaces, setSpaces] = useState<SharedSpaceSummaryDto[]>([]);
  const [selectedSpaceId, setSelectedSpaceId] = useState<string | null>(null);
  const [detail, setDetail] = useState<SharedSpaceDetailDto | null>(null);
  const [parentFolderId, setParentFolderId] = useState<string | null>(null);
  const [searchQuery, setSearchQuery] = useState('');
  const [sortOrder, setSortOrder] = useState<SharedSpaceSortOrder>('name');
  const [creating, setCreating] = useState(false);
  const [newTitle, setNewTitle] = useState('');
  const [newMode, setNewMode] = useState<'folder' | 'board'>('folder');
  const [statusMessage, setStatusMessage] = useState<string | null>(null);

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
            </div>
          </div>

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
                      <small className="muted">
                        {item.ownerDisplayName}
                        {item.sizeBytes != null ? ` · ${formatBytes(item.sizeBytes)}` : ''}
                      </small>
                    </div>
                    <span className="badge">{badge.labelKey}</span>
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
