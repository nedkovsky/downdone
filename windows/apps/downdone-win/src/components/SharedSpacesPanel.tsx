import { SpaceDownloadActions } from './SpaceDownloadActions';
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
import type { createTranslator } from '../i18n/translations';
import { startNativeSpaceHost } from '../p2p/nativeSpaceHost';
import {
  copyHostText,
  initialManualApprovalState,
  initialSpaceHostState,
  initialSpaceLifecycleState,
  isSpaceActionBlockedWhileHosting,
  SpaceHostController,
  SpaceLifecycleController,
  SpaceManualApprovalController,
} from '../p2p/spaceHostController';
import type {
  ManualApprovalErrorCode,
  ManualApprovalState,
  SpaceHostErrorCode,
  SpaceHostSessionState,
  SpaceLifecycleErrorCode,
  SpaceLifecycleState,
} from '../p2p/spaceHostController';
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
  t: ReturnType<typeof createTranslator>;
  onError: (e: unknown) => void;
}

function hostErrorMessage(
  errorCode: SpaceHostErrorCode | null,
  t: ReturnType<typeof createTranslator>,
): string {
  switch (errorCode) {
    case 'ROTATE_REQUIRED':
      return 'Rotate the invitation before starting a live session.';
    case 'UNAUTHORIZED':
      return 'Only the organizer can host this Shared Space.';
    case 'OWNER_MISMATCH':
      return 'Stored room credential does not match this organizer identity.';
    case 'ORIGIN_MISMATCH':
      return 'Signaling origin verification failed for this space.';
    case 'HOST_CREDENTIAL_MISSING':
      return 'No host credential is stored for this space on this device.';
    case 'INVALID_CREDENTIAL':
      return 'Stored host credential is invalid.';
    case 'SECRET_STORE_UNAVAILABLE':
      return 'Secure credential storage is unavailable. No insecure fallback is used.';
    case 'REDIRECT_BLOCKED':
      return 'Signaling server returned a blocked redirect.';
    case 'NETWORK_ERROR':
      return 'Network error while contacting the signaling server.';
    case 'SPACE_CLOSED':
      return 'This Shared Space was permanently closed.';
    case 'SPACE_EXPIRED':
      return 'This Shared Space has expired.';
    case 'INVITE_INVALID':
      return 'The current invitation was revoked or expired. Rotate Invite and try again.';
    case 'SPACE_UNAVAILABLE':
      return 'This Shared Space is not active right now.';
    case 'REGISTRATION_FAILED':
      return 'Could not register this Shared Space with the signaling server.';
    case 'INVALID_INVITATION':
      return 'Invalid host invitation. Rotate Invite and try again.';
    case 'HOST_AUTH_FAILED':
      return 'Host authentication failed.';
    case 'TIMEOUT':
      return 'Connection timed out while starting the live session.';
    case 'CONNECTION_FAILED':
    case 'DISCONNECTED':
      return 'Connection to the signaling server was interrupted.';
    case 'DECISION_FAILED':
      return 'Could not submit the guest join decision.';
    case 'STORE_FAILED':
      return 'Local Shared Space storage failed.';
    case 'UNAVAILABLE':
      return 'Live Shared Spaces hosting is only available in development builds.';
    default:
      return t('statusFailed');
  }
}

function hostEndedMessage(endedCode: string | null): string {
  switch (endedCode) {
    case 'SPACE_PAUSED':
      return 'Session ended by server (space paused).';
    case 'SPACE_SAVED':
      return 'Session ended by server (space saved).';
    case 'SPACE_CLOSED':
      return 'Session ended by server (space closed).';
    case 'SPACE_EXPIRED':
      return 'Session ended because the space expired.';
    default:
      return 'Local host session stopped. This does not pause, save, or delete the space on the server.';
  }
}

function manualApprovalErrorMessage(code: ManualApprovalErrorCode | null): string {
  switch (code) {
    case 'UNAUTHORIZED':
      return 'Only the organizer can change manual approval for this space.';
    case 'SPACE_UNAVAILABLE':
      return 'This Shared Space is not active right now.';
    case 'UNAVAILABLE':
      return 'Manual approval is only available in development builds.';
    default:
      return 'Could not save the manual approval setting. Your previous setting was kept; try again.';
  }
}

function lifecycleErrorMessage(code: SpaceLifecycleErrorCode | null): string {
  switch (code) {
    case 'UNAUTHORIZED':
      return 'Only the organizer can manage this space.';
    case 'OWNER_MISMATCH':
      return 'Stored room credential does not match this organizer identity.';
    case 'ORIGIN_MISMATCH':
      return 'Signaling origin verification failed for this space.';
    case 'HOST_CREDENTIAL_MISSING':
      return 'This server room has no stored organizer credential on this device. Local data was kept intact; remote lifecycle control is unavailable.';
    case 'REGISTRATION_UNCERTAIN':
      return 'Registration status for this space is uncertain after a previous error or interrupted response. Start Sharing to reconcile before pausing, saving, or deleting.';
    case 'INVALID_CREDENTIAL':
      return 'Stored host credential is invalid.';
    case 'SECRET_STORE_UNAVAILABLE':
      return 'Secure credential storage is unavailable. No insecure fallback is used.';
    case 'ROOM_NOT_FOUND':
      return 'The room was not found on the server. Local data was kept intact.';
    case 'SPACE_CLOSED':
      return 'This Shared Space has been permanently closed and cannot be reopened.';
    case 'SPACE_EXPIRED':
      return 'This Shared Space has expired and cannot be reopened or saved.';
    case 'REDIRECT_BLOCKED':
      return 'Signaling server returned a blocked redirect.';
    case 'RATE_LIMITED':
      return 'Too many requests. Wait a moment and try again.';
    case 'NETWORK_ERROR':
      return 'Network error or lost response from the server. Retry safely to confirm state.';
    case 'LOCAL_PERSIST_FAILED':
      return 'The server confirmed this action, but saving locally failed. Retry to finish updating local state.';
    case 'TRANSITION_IN_PROGRESS':
      return 'Another lifecycle action is already in progress for this space.';
    case 'UNAVAILABLE':
      return 'Space lifecycle actions are only available in development builds.';
    default:
      return 'Could not complete the space lifecycle action. Try again.';
  }
}

export function SharedSpacesPanel({ t, onError }: SharedSpacesPanelProps) {
  const [spaces, setSpaces] = useState<Awaited<ReturnType<typeof api.spacesList>>>([]);
  const [selectedSpaceId, setSelectedSpaceId] = useState<string | null>(null);
  const [loadedDetail, setDetail] = useState<SharedSpaceDetailDto | null>(null);
  const detail = loadedDetail?.summary.spaceId === selectedSpaceId ? loadedDetail : null;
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
  const [, updateFiles] = useState(0);
  const [hostState, setHostState] = useState<SpaceHostSessionState>(initialSpaceHostState);
  const [manualApprovalState, setManualApprovalState] = useState<ManualApprovalState>(
    initialManualApprovalState,
  );
  const [lifecycleState, setLifecycleState] = useState<SpaceLifecycleState>(
    initialSpaceLifecycleState,
  );
  const [copiedField, setCopiedField] = useState<'link' | 'pin' | null>(null);
  const [copyError, setCopyError] = useState<string | null>(null);

  const canvasRef = useRef<HTMLDivElement | null>(null);
  const controllerRef = useRef<SpaceHostController | null>(null);
  const approvalControllerRef = useRef<SpaceManualApprovalController | null>(null);
  const lifecycleControllerRef = useRef<SpaceLifecycleController | null>(null);
  const disposedRef = useRef(false);
  const selectedSpaceIdRef = useRef<string | null>(null);
  const filterRef = useRef({ parentFolderId, searchQuery, sortOrder });
  const detailRequestSeqRef = useRef(0);
  const listRequestSeqRef = useRef(0);
  const copyResetTimerRef = useRef<number | null>(null);
  const onErrorRef = useRef(onError);
  onErrorRef.current = onError;
  filterRef.current = { parentFolderId, searchQuery, sortOrder };
  selectedSpaceIdRef.current = selectedSpaceId;

  const isHosting = isSpaceActionBlockedWhileHosting(hostState.phase);
  const isLifecycleBusy = Boolean(
    selectedSpaceId && lifecycleState.spaceId === selectedSpaceId && lifecycleState.busyAction !== null,
  );
  const isHostForSelectedSpace = Boolean(selectedSpaceId && hostState.spaceId === selectedSpaceId);
  const activeHostState = isHostForSelectedSpace ? hostState : initialSpaceHostState;

  const loadList = useCallback(async () => {
    const seq = ++listRequestSeqRef.current;
    const list = await api.spacesList();
    if (disposedRef.current || seq !== listRequestSeqRef.current) return;
    setSpaces(list);
    setSelectedSpaceId((prev) =>
      prev && list.some((s) => s.spaceId === prev) ? prev : (list[0]?.spaceId ?? null),
    );
  }, []);

  const loadDetail = useCallback(
    async (spaceId: string) => {
      if (disposedRef.current || selectedSpaceIdRef.current !== spaceId) return;
      const seq = ++detailRequestSeqRef.current;
      const { parentFolderId: folderId, searchQuery: query, sortOrder: sort } = filterRef.current;
      const next = await api.spacesGetDetail(spaceId, folderId, query, sort, true);
      if (
        disposedRef.current
        || seq !== detailRequestSeqRef.current
        || selectedSpaceIdRef.current !== spaceId
      ) {
        return;
      }
      setDetail(next);
    },
    [],
  );

  const loadListRef = useRef(loadList);
  loadListRef.current = loadList;
  const loadDetailRef = useRef(loadDetail);
  loadDetailRef.current = loadDetail;

  useEffect(() => {
    disposedRef.current = false;
    const lifecycleController = new SpaceLifecycleController({
      isDev: import.meta.env.DEV,
      onChange: (next) => {
        if (!disposedRef.current) setLifecycleState(next);
      },
      onCompleted: (spaceId, action, result) => {
        if (disposedRef.current) return;
        const currentHost = controllerRef.current;
        if (
          currentHost
          && currentHost.getState().spaceId === spaceId
          && (action === 'pause' || action === 'delete' || action === 'save')
        ) {
          currentHost.stop();
        }
        const isSelected = selectedSpaceIdRef.current === spaceId;
        if (action === 'delete') {
          if (isSelected) {
            setConfirmCloseSpace(false);
            setConfirmSaveSpace(false);
            setDetail(null);
            setSelectedSpaceId(null);
            setStatusMessage(
              result.serverConfirmed
                ? 'Space closed on the server for all participants. Local originals and downloads kept intact.'
                : 'Local space closed. Local originals and downloads kept intact.',
            );
          }
          void loadListRef.current().catch((err) => {
            if (!disposedRef.current) onErrorRef.current(err);
          });
          return;
        }
        if (isSelected) {
          if (action === 'save') {
            setConfirmSaveSpace(false);
            const savedPaused = result.detail?.summary.state === 'paused';
            setStatusMessage(
              savedPaused
                ? 'Board saved as a persistent Shared Folder. It remains paused until you reopen it.'
                : 'Board saved as a persistent Shared Folder. Temporary invites and browser guests were dropped.',
            );
          } else if (action === 'pause') {
            setStatusMessage(
              result.serverConfirmed
                ? 'Space paused on the server. Guests were disconnected; catalog and permanent members were kept.'
                : 'Local space paused. Permanent members and catalog were kept.',
            );
          } else if (action === 'reopen') {
            setStatusMessage(
              result.serverConfirmed
                ? 'Space reopened on the server with a fresh invite. You can start sharing now.'
                : 'Local space reopened with a fresh invite.',
            );
          }
          void loadDetailRef.current(spaceId).catch((err) => {
            if (!disposedRef.current) onErrorRef.current(err);
          });
        }
        void loadListRef.current().catch((err) => {
          if (!disposedRef.current) onErrorRef.current(err);
        });
      },
    });
    lifecycleControllerRef.current = lifecycleController;
    if (selectedSpaceIdRef.current) {
      lifecycleController.switchSpace(selectedSpaceIdRef.current);
    }

    const approvalController = new SpaceManualApprovalController({
      isDev: import.meta.env.DEV,
      save: (spaceId, enabled) => api.spacesSetManualApproval(spaceId, enabled),
      isBlocked: () =>
        isSpaceActionBlockedWhileHosting(controllerRef.current?.getState().phase ?? 'idle')
        || (lifecycleControllerRef.current?.isBusy(selectedSpaceIdRef.current) ?? false),
      onChange: (next) => {
        if (!disposedRef.current) setManualApprovalState(next);
      },
      onSaved: (summary) => {
        if (disposedRef.current || selectedSpaceIdRef.current !== summary.spaceId) return;
        setSpaces((prev) => prev.map((s) => (s.spaceId === summary.spaceId ? summary : s)));
        // Keep the confirmed policy visible while refreshing the current folder/filter.
        setDetail((prev) =>
          prev && prev.summary.spaceId === summary.spaceId
            ? { ...prev, summary: { ...prev.summary, manualApproval: summary.manualApproval } }
            : prev,
        );
        void loadDetailRef.current(summary.spaceId).catch((err) => {
          if (!disposedRef.current) onErrorRef.current(err);
        });
      },
    });
    approvalControllerRef.current = approvalController;
    if (selectedSpaceIdRef.current) {
      approvalController.switchSpace(selectedSpaceIdRef.current);
    }
    const controller = new SpaceHostController((id, notify, options) =>
      startNativeSpaceHost(id, notify, { ...options, onFileStatus: () => {
        if (!disposedRef.current) updateFiles(n => n + 1);
      } }), {
      isDev: import.meta.env.DEV,
      canStart: (spaceId) =>
        !(approvalControllerRef.current?.isSaving(spaceId) ?? false)
        && !(lifecycleControllerRef.current?.isBusy(spaceId) ?? false),
      onChange: (next) => {
        if (!disposedRef.current) setHostState(next);
      },
      onMembersChanged: (spaceId) => {
        if (disposedRef.current || selectedSpaceIdRef.current !== spaceId) return;
        void loadDetailRef.current(spaceId).catch((err) => {
          if (!disposedRef.current) onErrorRef.current(err);
        });
      },
      onCatalogChanged: (spaceId) => {
        if (disposedRef.current || selectedSpaceIdRef.current !== spaceId) return;
        void loadDetailRef.current(spaceId).catch((err) => {
          if (!disposedRef.current) onErrorRef.current(err);
        });
      },
    });
    controllerRef.current = controller;
    return () => {
      disposedRef.current = true;
      controllerRef.current = null;
      approvalControllerRef.current = null;
      lifecycleControllerRef.current = null;
      if (copyResetTimerRef.current !== null) {
        window.clearTimeout(copyResetTimerRef.current);
        copyResetTimerRef.current = null;
      }
      lifecycleController.dispose();
      approvalController.dispose();
      controller.dispose();
    };
  }, []);

  useEffect(() => {
    void loadList().catch(onError);
  }, [loadList, onError]);

  useEffect(() => {
    const stopped = controllerRef.current?.switchSpace(selectedSpaceId) ?? false;
    approvalControllerRef.current?.switchSpace(selectedSpaceId);
    lifecycleControllerRef.current?.switchSpace(selectedSpaceId);
    if (stopped) {
      setStatusMessage('Live host session stopped because you switched spaces.');
    }
    if (!selectedSpaceId) {
      detailRequestSeqRef.current += 1;
      setDetail(null);
      return;
    }
    void loadDetail(selectedSpaceId).catch(onError);
  }, [selectedSpaceId, parentFolderId, searchQuery, sortOrder, loadDetail, onError]);

  useEffect(() => {
    setConfirmSaveSpace(false);
    setConfirmCloseSpace(false);
    setEditingNoteId(null);
    setNoteComposerOpen(false);
    setLinkComposerOpen(false);
  }, [selectedSpaceId]);

  useEffect(() => {
    if (isHosting || isLifecycleBusy) {
      setConfirmSaveSpace(false);
      setConfirmCloseSpace(false);
    }
  }, [isHosting, isLifecycleBusy]);

  useEffect(() => {
    setCopiedField(null);
    setCopyError(null);
    if (copyResetTimerRef.current !== null) {
      window.clearTimeout(copyResetTimerRef.current);
      copyResetTimerRef.current = null;
    }
  }, [hostState.phase, hostState.inviteUrl, hostState.pin]);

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
      if (controllerRef.current?.switchSpace(created.summary.spaceId)) {
        setStatusMessage('Live host session stopped because you switched spaces.');
      }
      approvalControllerRef.current?.switchSpace(created.summary.spaceId);
      lifecycleControllerRef.current?.switchSpace(created.summary.spaceId);
      setNewTitle('');
      setCreating(false);
      setParentFolderId(null);
      selectedSpaceIdRef.current = created.summary.spaceId;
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
      await api.spacesPublishPaths(selectedSpaceId, paths, parentFolderId);
      await loadDetail(selectedSpaceId);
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
        await api.spacesUpdateNote(selectedSpaceId, editingNoteId, noteText);
        await loadDetail(selectedSpaceId);
      } else {
        await api.spacesCreateNote(
          selectedSpaceId,
          noteTitle,
          noteText,
          parentFolderId,
        );
        await loadDetail(selectedSpaceId);
      }
      setNoteComposerOpen(false);
      setEditingNoteId(null);
      setNoteTitle('');
      setNoteText('');
    } catch (e) {
      onError(e);
    }
  };

  const handleCopyHostField = async (field: 'link' | 'pin', value: string | null) => {
    setCopyError(null);
    const ok = await copyHostText(value);
    if (disposedRef.current) return;
    if (!ok) {
      setCopiedField(null);
      setCopyError(
        field === 'link'
          ? 'Could not copy the invite link to the clipboard.'
          : 'Could not copy the PIN to the clipboard.',
      );
      return;
    }
    setCopiedField(field);
    if (copyResetTimerRef.current !== null) {
      window.clearTimeout(copyResetTimerRef.current);
    }
    copyResetTimerRef.current = window.setTimeout(() => {
      copyResetTimerRef.current = null;
      if (!disposedRef.current) setCopiedField((curr) => (curr === field ? null : curr));
    }, 2200);
  };

  const handleCreateLink = async () => {
    if (!selectedSpaceId) return;
    if (!isSafeSpaceLinkUrl(linkUrl)) {
      onError(new Error('Only http:// and https:// URLs are allowed in Shared Spaces.'));
      return;
    }
    try {
      await api.spacesCreateLink(selectedSpaceId, linkTitle, linkUrl, parentFolderId);
      if (selectedSpaceIdRef.current !== selectedSpaceId) return;
      await loadDetail(selectedSpaceId);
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

  const renderDownload = (item: SharedSpaceItemDto) => {
    const queue = controllerRef.current?.downloads(item.spaceId);
    if (!queue || item.kind !== 'file' || item.sizeBytes == null ||
        item.authorDeviceId === detail?.summary.organizerDeviceId) return null;
    return <SpaceDownloadActions queue={queue} t={t} itemId={item.itemId} size={item.sizeBytes}
      name={item.fileDisplayName ?? item.title} available={queue.fileStatus(item.itemId)?.isOriginalVerified === true} />;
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
                  const nextId = e.target.value;
                  if (controllerRef.current?.switchSpace(nextId)) {
                    setStatusMessage('Live host session stopped because you switched spaces.');
                  }
                  approvalControllerRef.current?.switchSpace(nextId);
                  lifecycleControllerRef.current?.switchSpace(nextId);
                  setParentFolderId(null);
                  selectedSpaceIdRef.current = nextId;
                  setSelectedSpaceId(nextId);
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

      {detail && (() => {
        const isOrganizer = detail.summary.isLocalOrganizer;
        const spaceState = detail.summary.state;
        const controlStatus = detail.summary.hostControlStatus;
        const lifecycleBlockedByCredential =
          controlStatus !== 'available' && controlStatus !== 'missing';
        const canEditContent = isOrganizer && spaceState === 'active' && !isLifecycleBusy;
        const canSaveBoard =
          isOrganizer
          && detail.summary.mode === 'board'
          && (spaceState === 'active' || spaceState === 'paused')
          && !lifecycleBlockedByCredential;
        const canPause = isOrganizer && spaceState === 'active' && !lifecycleBlockedByCredential;
        const canReopen = isOrganizer && spaceState === 'paused' && !lifecycleBlockedByCredential;
        const canClosePermanently =
          isOrganizer && spaceState !== 'closed' && !lifecycleBlockedByCredential;
        const activeLifecycleError =
          lifecycleState.spaceId === detail.summary.spaceId ? lifecycleState.errorCode : null;

        return (
        <section className="bento-card share-panel" aria-label={detail.summary.title}>
          <div className="share-section-heading">
            <div>
              <h2>{detail.summary.title}</h2>
              <small className="muted">
                {detail.summary.mode === 'folder' ? 'Persistent Folder' : 'Temporary Board'} ·{' '}
                {spaceState}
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
                    .then(() => loadDetail(detail.summary.spaceId))
                    .catch(onError)
                }
              >
                View: {detail.summary.preferredView === 'list' ? 'List' : 'Board'}
              </button>
              <button type="button" disabled={!canEditContent} onClick={() => void handlePublish(false)}>
                Add Files
              </button>
              <button type="button" disabled={!canEditContent} onClick={() => void handlePublish(true)}>
                Add Folder
              </button>
              <button
                type="button"
                disabled={!canEditContent}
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
                disabled={!canEditContent}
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
              {isOrganizer && (
                <button
                  type="button"
                  disabled={!canEditContent || isHosting}
                  title={isHosting ? 'Stop the live session before rotating the invite.' : undefined}
                  onClick={() => {
                    if (!canEditContent || isHosting) return;
                    void api
                      .spacesRotateInvite(detail.summary.spaceId)
                      .then(() => loadDetail(detail.summary.spaceId))
                      .then(() => {
                        setStatusMessage('Previous invite revoked and rotated.');
                      })
                      .catch(onError);
                  }}
                >
                  Rotate Invite
                </button>
              )}
              <button type="button" onClick={() => setShowParticipants((v) => !v)}>
                Participants (
                {detail.members.filter((m) => m.status === 'pending').length + activeHostState.pendingRequests.length} pending)
              </button>
              {canPause && (
                <button
                  type="button"
                  disabled={isLifecycleBusy}
                  onClick={() => {
                    setConfirmSaveSpace(false);
                    setConfirmCloseSpace(false);
                    setStatusMessage(null);
                    void lifecycleControllerRef.current?.run(
                      detail.summary.spaceId,
                      'pause',
                      () => api.spacesPauseSpace(detail.summary.spaceId),
                    );
                  }}
                >
                  {lifecycleState.busyAction === 'pause' ? 'Pausing…' : 'Pause'}
                </button>
              )}
              {canReopen && (
                <button
                  type="button"
                  disabled={isLifecycleBusy}
                  onClick={() => {
                    setConfirmSaveSpace(false);
                    setConfirmCloseSpace(false);
                    setStatusMessage(null);
                    void lifecycleControllerRef.current?.run(
                      detail.summary.spaceId,
                      'reopen',
                      () => api.spacesReopenSpace(detail.summary.spaceId),
                    );
                  }}
                >
                  {lifecycleState.busyAction === 'reopen' ? 'Reopening…' : 'Reopen'}
                </button>
              )}
              {canSaveBoard && (
                <button
                  type="button"
                  disabled={isLifecycleBusy}
                  onClick={() => {
                    if (isLifecycleBusy) return;
                    setConfirmSaveSpace((v) => !v);
                    setConfirmCloseSpace(false);
                  }}
                >
                  Save Space
                </button>
              )}
              {canClosePermanently && (
                <button
                  type="button"
                  disabled={isLifecycleBusy}
                  onClick={() => {
                    if (isLifecycleBusy) return;
                    setConfirmCloseSpace((v) => !v);
                    setConfirmSaveSpace(false);
                  }}
                >
                  Close for All
                </button>
              )}
            </div>
          </div>

          {activeLifecycleError && (
            <small className="error-text" role="alert">
              {lifecycleErrorMessage(activeLifecycleError)}
            </small>
          )}

          {isOrganizer && controlStatus === 'store_unavailable' && (
            <small className="error-text" role="alert">
              Secure credential storage is unavailable. Remote lifecycle controls are blocked with no plaintext fallback.
            </small>
          )}

          {isOrganizer && controlStatus === 'unmanaged_remote' && (
            <small className="muted">
              This room already exists on the server, but its organizer credential is not stored on this device. Local data is kept intact, and remote pause/save/delete controls are unavailable.
            </small>
          )}

          {isOrganizer && controlStatus === 'registration_uncertain' && (
            <small className="error-text" role="alert">
              Remote registration status for this space is uncertain (a prior request was interrupted or the credential could not be saved). Local pause, save, and delete are blocked until you reconcile with the server via Start Sharing.
            </small>
          )}

          {isOrganizer && (controlStatus === 'owner_mismatch' || controlStatus === 'origin_mismatch' || controlStatus === 'invalid') && (
            <small className="error-text" role="alert">
              Stored room credential does not match this organizer or signaling origin.
            </small>
          )}

          {import.meta.env.DEV && (() => {
            const hasLocalInvite = Boolean(detail.summary.activeInviteUrl);
            const isSavingManualApproval =
              manualApprovalState.spaceId === detail.summary.spaceId && manualApprovalState.saving;
            const manualApprovalErrorCode =
              manualApprovalState.spaceId === detail.summary.spaceId
                ? manualApprovalState.errorCode
                : null;
            const canStartHost =
              !isHosting
              && !isLifecycleBusy
              && !isSavingManualApproval
              && spaceState === 'active'
              && isOrganizer
              && hasLocalInvite;
            const canEditManualApproval =
              isOrganizer
              && spaceState === 'active'
              && !isHosting
              && !isLifecycleBusy
              && !isSavingManualApproval;
            const livePhase = activeHostState.phase;
            const readySecrets =
              livePhase === 'ready' && activeHostState.inviteUrl && activeHostState.pin
                ? { inviteUrl: activeHostState.inviteUrl, pin: activeHostState.pin }
                : null;
            const phaseLabel =
              livePhase === 'starting'
                ? t('p2pStatusConnecting')
                : livePhase === 'ready'
                  ? t('active')
                  : livePhase === 'stopped'
                    ? t('p2pStatusCancelled')
                    : livePhase === 'error'
                      ? t('statusFailed')
                      : 'Offline';

            return (
              <div className="space-create-box" aria-label="Live session">
                <div className="share-section-heading">
                  <div>
                    <strong>Live Session (DEV)</strong>{' '}
                    <span className="badge">{phaseLabel}</span>
                    {livePhase === 'ready' && (
                      <small className="muted">
                        {' '}· {activeHostState.connectedPeers.length} connected
                      </small>
                    )}
                  </div>
                  <div className="share-row-actions">
                    {!isHosting ? (
                      <button
                        type="button"
                        disabled={!canStartHost}
                        onClick={() => {
                          if (approvalControllerRef.current?.isSaving(detail.summary.spaceId)) return;
                          setStatusMessage(null);
                          void controllerRef.current?.start(detail.summary.spaceId);
                        }}
                      >
                        {livePhase === 'error' ? t('retry') : t('startSharing')}
                      </button>
                    ) : (
                      <button
                        type="button"
                        onClick={() => {
                          controllerRef.current?.stop();
                        }}
                      >
                        {t('stopSharing')}
                      </button>
                    )}
                  </div>
                </div>

                <small className="muted">
                  Switching spaces or leaving this panel stops the live session automatically.
                  Stopping closes only your local connection and does not pause, save, or delete
                  the space on the server.
                </small>

                {isOrganizer && (
                  <div className="space-create-box">
                    <label>
                      <input
                        type="checkbox"
                        checked={detail.summary.manualApproval}
                        disabled={!canEditManualApproval}
                        onChange={(e) => {
                          void approvalControllerRef.current?.setEnabled(
                            detail.summary.spaceId,
                            e.target.checked,
                          );
                        }}
                      />{' '}
                      Approve new participants manually
                    </label>
                    <small className="muted">
                      When enabled, new guests with a valid invite, name, and PIN wait for your
                      approval. When disabled, they join automatically. Previously trusted devices
                      can still reconnect automatically.
                    </small>
                    {isSavingManualApproval && (
                      <small className="muted">Saving manual approval setting…</small>
                    )}
                    {isHosting && (
                      <small className="muted">
                        Locked while the live session is starting or active; policy is read on start.
                      </small>
                    )}
                    {manualApprovalErrorCode && (
                      <small className="error-text" role="alert">
                        {manualApprovalErrorMessage(manualApprovalErrorCode)}
                      </small>
                    )}
                  </div>
                )}

                {isHosting && (
                  <small className="muted">
                    Rotate Invite is blocked while the live session is active. Use Pause or Close for All for server-side lifecycle changes.
                  </small>
                )}

                {livePhase === 'ready' && activeHostState.hostControlAvailable === false && (
                  <small className="muted">
                    Signed host entry succeeded, but no room credential is stored on this device. Remote pause, save, and delete controls are unavailable.
                  </small>
                )}

                {!isHosting && detail.summary.state === 'active' && !isOrganizer && (
                  <small className="muted">Only the organizer can host this Shared Space.</small>
                )}

                {!isHosting && detail.summary.state === 'active' && isOrganizer && !hasLocalInvite && (
                  <small className="muted">
                    No active invite is loaded in this session. Click Rotate Invite to create one
                    before starting.
                  </small>
                )}

                {livePhase === 'stopped' && (
                  <small className="muted">{hostEndedMessage(activeHostState.endedCode)}</small>
                )}

                {livePhase === 'error' && (
                  <small className="error-text" role="alert">
                    {hostErrorMessage(activeHostState.errorCode, t)}
                  </small>
                )}

                {readySecrets && (
                  <div className="share-row-actions">
                    <span className="badge" aria-label="PIN">
                      PIN: <code>{readySecrets.pin}</code>
                    </span>
                    <button
                      type="button"
                      onClick={() => void handleCopyHostField('link', readySecrets.inviteUrl)}
                    >
                      <Copy size={14} aria-hidden="true" />{' '}
                      {copiedField === 'link' ? t('copied') : t('copyLink')}
                    </button>
                    <button
                      type="button"
                      onClick={() => void handleCopyHostField('pin', readySecrets.pin)}
                    >
                      <Copy size={14} aria-hidden="true" />{' '}
                      {copiedField === 'pin' ? t('copied') : 'Copy PIN'}
                    </button>
                  </div>
                )}

                {copyError && (
                  <small className="error-text" role="alert">{copyError}</small>
                )}

                {activeHostState.pendingRequests.length > 0 && (
                  <div className="space-create-box">
                    <strong>Pending join requests</strong>
                    <ul className="share-rows">
                      {activeHostState.pendingRequests.map((req) => (
                        <li className="share-row" key={req.requestId}>
                          <div className="share-row-copy">
                            <strong>{req.displayName}</strong>
                            <small className="muted">{t('p2pStatusWaiting')}</small>
                          </div>
                          <div className="share-row-actions">
                            <button
                              type="button"
                              disabled={req.deciding}
                              onClick={() => void controllerRef.current?.decide(req.requestId, true)}
                            >
                              {t('accept')}
                            </button>
                            <button
                              type="button"
                              disabled={req.deciding}
                              onClick={() => void controllerRef.current?.decide(req.requestId, false)}
                            >
                              {t('decline')}
                            </button>
                          </div>
                        </li>
                      ))}
                    </ul>
                  </div>
                )}
              </div>
            );
          })()}

          {confirmSaveSpace && (
            <div className="space-create-box">
              <small className="muted">
                Convert temporary board into a persistent Shared Folder, remove its expiration, drop
                temporary invites and browser guest sessions, and keep approved permanent members?
                {spaceState === 'paused' ? ' Saving while paused will not reopen the space.' : ''}
              </small>
              <div className="share-row-actions">
                <button type="button" onClick={() => setConfirmSaveSpace(false)}>
                  Cancel
                </button>
                <button
                  type="button"
                  disabled={isLifecycleBusy}
                  onClick={() => {
                    if (isLifecycleBusy) return;
                    void lifecycleControllerRef.current?.run(
                      detail.summary.spaceId,
                      'save',
                      () => api.spacesSaveSpace(detail.summary.spaceId),
                    );
                  }}
                >
                  {lifecycleState.busyAction === 'save' ? 'Saving…' : 'Confirm Save Space'}
                </button>
              </div>
            </div>
          )}

          {confirmCloseSpace && (
            <div className="space-create-box">
              <small className="muted">
                Permanently close this Shared Space for all participants? Invite links and shared
                catalog access stop immediately and cannot be reopened. Your local original files
                and downloads remain untouched.
              </small>
              <div className="share-row-actions">
                <button type="button" onClick={() => setConfirmCloseSpace(false)}>
                  Cancel
                </button>
                <button
                  type="button"
                  disabled={isLifecycleBusy}
                  onClick={() => {
                    if (isLifecycleBusy) return;
                    void lifecycleControllerRef.current?.run(
                      detail.summary.spaceId,
                      'delete',
                      () => api.spacesCloseSpace(detail.summary.spaceId, 'Organizer closed space'),
                    );
                  }}
                >
                  {lifecycleState.busyAction === 'delete' ? 'Closing…' : 'Confirm Close for All'}
                </button>
              </div>
            </div>
          )}

          {showParticipants && (
            <div className="space-create-box">
              <strong>Participants</strong>
              <ul className="share-rows">
                {detail.members.map((m) => {
                  const isLiveConnected = activeHostState.connectedPeers.some(
                    (peer) => peer.peerId === m.deviceId,
                  );
                  return (
                  <li className="share-row" key={m.deviceId}>
                    <div className="share-row-copy">
                      <strong>{m.displayName}</strong>
                      <small className="muted">
                        {m.role} · {m.status}
                        {m.isTemporaryGuest ? ' · Guest' : ''}
                        {isLiveConnected ? ' · Live' : ''}
                      </small>
                    </div>
                    {isOrganizer && spaceState === 'active' && !isLifecycleBusy && (
                      m.status === 'pending' ? (
                        <>
                          <button
                            type="button"
                            onClick={() =>
                              void api
                                .spacesApproveMember(detail.summary.spaceId, m.deviceId, 'viewer')
                                .then(() => loadDetail(detail.summary.spaceId))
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
                                .then(() => loadDetail(detail.summary.spaceId))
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
                                .then(() => loadDetail(detail.summary.spaceId))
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
                                  .then(() => loadDetail(detail.summary.spaceId))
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
                                  .then(() => loadDetail(detail.summary.spaceId))
                                  .catch(onError)
                              }
                            >
                              Revoke
                            </button>
                          </>
                        )
                      )
                    )}
                  </li>
                  );
                })}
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
                    .then(() => loadDetail(detail.summary.spaceId))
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
                      {renderDownload(item)}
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
                      {renderDownload(item)}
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
                          .then(() => loadDetail(detail.summary.spaceId))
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
        );
      })()}
    </div>
  );
}
