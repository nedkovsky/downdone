import { useCallback, useEffect, useRef, useState } from 'react';
import { Archive, CornerLeftUp, Eye, Upload } from 'lucide-react';
import { getCurrentWebview } from '@tauri-apps/api/webview';
import { ask, open } from '@tauri-apps/plugin-dialog';
import { ArchiveBrowserView } from '../components/ArchiveBrowserView';
import { CloudPreviewModal, type PreviewModalItem } from '../components/CloudPreviewModal';
import { ProviderIcon } from '../components/ProviderIcon';
import { api } from '../api/tauri';
import { errorMessage } from '../components/RenameAccountModal';
import { createTranslator, resolveLanguage } from '../i18n/translations';
import type { AccountDto, AppSettings, DownloadJobDto, StorageItemDto } from '../types/ipc';
import {
  type CloudPlanEntry,
  cloudPlanBytes,
  cloudPlanFits,
  excludedFromCloudPlan,
  scanCloudDownloadPlan,
  selectedCloudPlanEntries,
} from '../utils/cloudDownloadPlan';
import { formatBytes, formatRelativeDate } from '../utils/format';
import { isZipArchiveName } from '../utils/archive';
import { buildPreviewQueue, isPreviewableName } from '../utils/preview';

function localItemName(path: string): string {
  return path.split(/[\\/]/).filter(Boolean).pop() ?? path;
}

function remoteDisplayPath(account: AccountDto, path: string): string {
  if (account.remoteName) {
    return path ? `${account.remoteName}:${path}` : `${account.remoteName}:`;
  }
  return path ? `${account.displayName}/${path}` : account.displayName;
}

interface PlanRequest {
  roots: StorageItemDto[];
  destination: string;
}

function destinationPath(directory: string, parts: string[]): string {
  const separator = directory.includes('\\') ? '\\' : '/';
  return [directory.replace(/[\\/]+$/, ''), ...parts].join(separator);
}

export function StorageBrowserView({
  accountId,
  initialPath = '',
  accounts,
  settings,
  jobs,
  onAccount,
  onSettings,
  onConflict,
  onToast,
}: {
  accountId: string;
  initialPath?: string;
  accounts: AccountDto[];
  settings: AppSettings;
  jobs: DownloadJobDto[];
  onAccount: (id: string) => void;
  onSettings: () => void;
  onConflict: (paths: string[], description?: string) => Promise<'cancel' | 'skip' | 'replace'>;
  onToast: (s: string) => void;
}) {
  const t = createTranslator(settings.language);
  const ru = resolveLanguage(settings.language) === 'ru';
  const [path, setPath] = useState(initialPath);
  const [items, setItems] = useState<StorageItemDto[]>([]);
  const [selected, setSelected] = useState<string[]>([]);
  const [filter, setFilter] = useState('');
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState('');
  const [remaining, setRemaining] = useState(0);
  const [refresh, setRefresh] = useState(0);
  const [busy, setBusy] = useState(false);
  const [planRequest, setPlanRequest] = useState<PlanRequest | null>(null);
  const [focusedId, setFocusedId] = useState<string | null>(null);
  const [openedArchive, setOpenedArchive] = useState<StorageItemDto | null>(null);
  const [previewSession, setPreviewSession] = useState<{
    items: PreviewModalItem[];
    initialIndex: number;
    archiveSessionId?: string;
  } | null>(null);
  const [contextMenu, setContextMenu] = useState<{ item: StorageItemDto; x: number; y: number } | null>(null);
  const [isDropTargeted, setIsDropTargeted] = useState(false);
  const loadSequence = useRef(0);
  const seenUploads = useRef<Set<string>>(new Set());
  const previousAccount = useRef(accountId);
  const account = accounts.find((a) => a.id === accountId);
  const accountRef = useRef(account);
  const pathRef = useRef(path);
  const itemsRef = useRef(items);
  const openedArchiveRef = useRef(openedArchive);
  const busyRef = useRef(busy);
  const handleDropRef = useRef<(paths: string[]) => void>(() => {});
  accountRef.current = account;
  pathRef.current = path;
  itemsRef.current = items;
  openedArchiveRef.current = openedArchive;
  busyRef.current = busy;

  // Ignore stale listings so switching accounts or folders cannot overwrite
  // the current account/path with a previous response.
  const load = useCallback(async () => {
    const sequence = ++loadSequence.current;
    setLoading(true);
    setError('');
    try {
      const listing = await api.listDirectory(accountId, path);
      if (sequence !== loadSequence.current) return;
      setItems(listing.items);
      setSelected([]);
      setRemaining(0);
    } catch (e) {
      if (sequence !== loadSequence.current) return;
      setError(errorMessage(e));
      setItems([]);
      setRemaining(
        typeof e === 'object' && e !== null && 'retryAfterSeconds' in e
          ? Number(e.retryAfterSeconds) || 0
          : 0,
      );
    } finally {
      if (sequence === loadSequence.current) setLoading(false);
    }
  }, [accountId, path]);

  useEffect(() => {
    void load();
  }, [load, refresh]);

  useEffect(() => {
    if (!remaining) return;
    const timer = window.setTimeout(() => setRemaining((n) => Math.max(0, n - 1)), 1000);
    return () => clearTimeout(timer);
  }, [remaining]);

  useEffect(() => {
    setPath(initialPath);
    setSelected([]);
    setOpenedArchive(null);
  }, [accountId, initialPath]);

  // Refresh the visible directory when an upload for this account completes.
  useEffect(() => {
    const completed = new Set(
      jobs
        .filter((j) => j.isUpload && j.accountId === accountId && j.status === 'completed')
        .map((j) => j.id),
    );
    if (previousAccount.current !== accountId) {
      previousAccount.current = accountId;
      seenUploads.current = completed;
      return;
    }
    const newlyCompleted = [...completed].filter((id) => !seenUploads.current.has(id));
    seenUploads.current = completed;
    if (newlyCompleted.length > 0) {
      setRefresh((n) => n + 1);
    }
  }, [jobs, accountId]);

  const shown = items
    .filter((i) => i.name.toLocaleLowerCase().includes(filter.toLocaleLowerCase()))
    .sort(
      (a, b) =>
        Number(b.isDirectory) - Number(a.isDirectory) || a.name.localeCompare(b.name),
    );

  const previewableShown = buildPreviewQueue(
    shown,
    (item) => item.isDirectory,
    (item) => item.name,
  );
  const activePreviewCandidate =
    previewableShown.find((item) => item.id === focusedId) ??
    previewableShown.find((item) => selected.includes(item.id)) ??
    null;

  const openPreviewForItem = useCallback(
    (targetItem: StorageItemDto) => {
      if (targetItem.isDirectory || !isPreviewableName(targetItem.name)) return;
      const modalItems: PreviewModalItem[] = previewableShown.map((item) => ({
        id: item.id,
        name: item.name,
        sizeBytes: item.sizeBytes,
        target: {
          kind: 'cloud',
          accountId,
          remotePath: item.remotePath,
          name: item.name,
          sizeBytes: item.sizeBytes,
          modifiedAt: item.modifiedAt,
        },
      }));
      const initialIndex = modalItems.findIndex((m) => m.id === targetItem.id);
      if (initialIndex < 0) return;
      setContextMenu(null);
      setPreviewSession({ items: modalItems, initialIndex });
    },
    [accountId, previewableShown],
  );

  const openPreviewForArchiveEntry = useCallback(
    (sessionId: string, entry: { id: string; name: string; isDirectory: boolean; uncompressedSize: number }, visibleEntries: Array<{ id: string; name: string; isDirectory: boolean; uncompressedSize: number }>) => {
      if (entry.isDirectory || !isPreviewableName(entry.name)) return;
      const queue = buildPreviewQueue(
        visibleEntries,
        (e) => e.isDirectory,
        (e) => e.name,
      );
      const modalItems: PreviewModalItem[] = queue.map((row) => ({
        id: row.id,
        name: row.name,
        sizeBytes: row.uncompressedSize,
        target: {
          kind: 'archiveEntry',
          sessionId,
          entryId: row.id,
          name: row.name,
          sizeBytes: row.uncompressedSize,
        },
      }));
      const initialIndex = modalItems.findIndex((m) => m.id === entry.id);
      if (initialIndex < 0) return;
      setContextMenu(null);
      setPreviewSession({ items: modalItems, initialIndex, archiveSessionId: sessionId });
    },
    [],
  );

  useEffect(() => {
    const closeMenu = () => setContextMenu(null);
    window.addEventListener('click', closeMenu);
    return () => window.removeEventListener('click', closeMenu);
  }, []);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (previewSession || planRequest || openedArchive) return;
      const target = event.target as HTMLElement | null;
      if (
        target &&
        (target.tagName === 'INPUT' ||
          target.tagName === 'TEXTAREA' ||
          target.tagName === 'SELECT' ||
          target.isContentEditable)
      ) {
        return;
      }
      if (event.code === 'Space' && activePreviewCandidate) {
        event.preventDefault();
        openPreviewForItem(activePreviewCandidate);
      } else if (event.altKey && event.key === 'ArrowUp' && path) {
        event.preventDefault();
        setPath(path.split('/').filter(Boolean).slice(0, -1).join('/'));
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [activePreviewCandidate, openPreviewForItem, openedArchive, path, planRequest, previewSession]);

  const toggle = (id: string) =>
    setSelected((s) => (s.includes(id) ? s.filter((x) => x !== id) : [...s, id]));

  async function downloadSingleItem(item: StorageItemDto) {
    setBusy(true);
    try {
      const destination = await api.pickDownloadFolder(settings.defaultDownloadDir);
      if (!destination) return;
      if (item.isDirectory) {
        setPlanRequest({ roots: [item], destination });
      } else {
        await queue(destination, [{ item, parts: [item.name] }], false);
      }
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  }

  async function queue(
    destination: string,
    candidates: { item: StorageItemDto; parts: string[] }[],
    planned: boolean,
  ) {
    const paths = candidates.map(({ parts }) => destinationPath(destination, parts));
    const exists = await api.checkPathsExist(paths);
    const conflict = (index: number) => exists[index] && (!planned || !candidates[index].item.isDirectory);
    let choice: 'cancel' | 'skip' | 'replace' | 'none' = settings.overwriteBehavior === 'ask'
      ? 'none' : settings.overwriteBehavior;
    if (exists.some((_, index) => conflict(index)) && settings.overwriteBehavior === 'ask') {
      choice = await onConflict(paths.filter((_, index) => conflict(index)));
    }
    if (choice === 'cancel') return false;
    const included = candidates.filter((_, index) => choice !== 'skip' || !conflict(index));
    if (!included.length) return true;
    await api.enqueueRcloneDownloads({
      accountId,
      destinationDir: destination,
      allowOverwrite: choice === 'replace',
      items: included.map(({ item: { remotePath, name, isDirectory, sizeBytes }, parts }) => ({
        remotePath, name, isDirectory, sizeBytes, relativePath: planned ? parts : undefined,
      })),
    });
    setSelected([]);
    onToast(ru ? 'Загрузка добавлена' : 'Download enqueued');
    return true;
  }

  async function download() {
    const chosen = items.filter((item) => selected.includes(item.id));
    setBusy(true);
    try {
      const destination = await api.pickDownloadFolder(settings.defaultDownloadDir);
      if (!destination) return;
      if (chosen.some((item) => item.isDirectory)) {
        setPlanRequest({ roots: chosen, destination });
      } else {
        await queue(destination, chosen.map((item) => ({ item, parts: [item.name] })), false);
      }
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  }

  async function promptReconnect() {
    try {
      const reconnect = await ask(t('uploadNeedsReconnectBody'), {
        title: t('uploadNeedsReconnectTitle'),
        kind: 'warning',
      });
      if (reconnect) onSettings();
    } catch (e) {
      setError(errorMessage(e));
    }
  }

  async function startUpload(files: boolean) {
    if (!account) return;
    // Capture the account, destination, and visible conflict set at picker
    // invocation. Authorization and picking can take time while the user
    // switches accounts or folders; uploads must not retarget.
    const destinationAccount = account;
    const parentPath = path;
    const existingByName = new Map(items.map((i) => [i.name, i]));
    const destination = remoteDisplayPath(destinationAccount, parentPath);
    if (destinationAccount.uploadAuthorization === 'requiresReconnect') {
      await promptReconnect();
      return;
    }
    if (destinationAccount.uploadAuthorization === 'unsupported') {
      setError(t('uploadUnavailable'));
      return;
    }
    try {
      const picked = await open({
        title: files ? t('uploadFiles') : t('uploadFolder'),
        multiple: files,
        directory: !files,
        canCreateDirectories: false,
      });
      if (!picked) return;
      const paths = Array.isArray(picked) ? picked : [picked];
      if (!paths.length) return;
      await enqueueUploads(
        paths,
        files ? 'files' : 'folders',
        destinationAccount,
        parentPath,
        existingByName,
        destination,
      );
    } catch (e) {
      setError(errorMessage(e));
    }
  }

  async function enqueueUploads(
    paths: string[],
    mode: 'files' | 'folders' | 'mixed',
    destinationAccount: AccountDto,
    parentPath: string,
    existingByName: Map<string, StorageItemDto>,
    destination: string,
  ) {
    setBusy(true);
    try {
      const conflicting = paths.filter((p) => existingByName.has(localItemName(p)));
      let choice: 'cancel' | 'skip' | 'replace' = 'skip';
      if (conflicting.length > 0) {
        choice = await onConflict(
          conflicting.map((p) => {
            const name = localItemName(p);
            return `${destination}/${name}`;
          }),
          t('uploadConflictDescription'),
        );
        if (choice === 'cancel') return;
      }
      const itemsToUpload = paths
        .filter((p) => {
          const name = localItemName(p);
          const existing = existingByName.get(name);
          if (!existing || choice !== 'skip') return true;
          if (mode === 'files') return false;
          if (mode === 'folders') return true;
          return existing.isDirectory;
        })
        .map((localPath) => {
          const name = localItemName(localPath);
          return {
            localPath,
            allowOverwrite: choice === 'replace' && existingByName.has(name),
          };
        });
      if (!itemsToUpload.length) return;
      await api.enqueueUploads({
        accountId: destinationAccount.id,
        remoteParentPath: parentPath,
        items: itemsToUpload,
      });
      onToast(
        t('uploadQueued', {
          count: itemsToUpload.length,
          destination,
        }),
      );
    } catch (e) {
      const message = errorMessage(e);
      setError(message);
      if (
        typeof e === 'object' &&
        e !== null &&
        'code' in e &&
        (e as { code?: string }).code === 'upload_permission'
      ) {
        await promptReconnect();
      }
    } finally {
      setBusy(false);
    }
  }

  handleDropRef.current = (droppedPaths: string[]) => {
    const destinationAccount = accountRef.current;
    if (!destinationAccount || openedArchiveRef.current || busyRef.current || !droppedPaths.length) {
      return;
    }
    const parentPath = pathRef.current;
    const existingByName = new Map(itemsRef.current.map((i) => [i.name, i]));
    const destination = remoteDisplayPath(destinationAccount, parentPath);
    void (async () => {
      if (destinationAccount.uploadAuthorization === 'requiresReconnect') {
        await promptReconnect();
        return;
      }
      if (destinationAccount.uploadAuthorization === 'unsupported') {
        setError(t('uploadUnavailable'));
        return;
      }
      await enqueueUploads(
        droppedPaths,
        'mixed',
        destinationAccount,
        parentPath,
        existingByName,
        destination,
      );
    })();
  };

  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    try {
      void getCurrentWebview()
        .onDragDropEvent((event) => {
          const payload = event.payload;
          if (payload.type === 'enter' || payload.type === 'over') {
            if (!openedArchiveRef.current && accountRef.current) {
              setIsDropTargeted(true);
            }
          } else if (payload.type === 'leave') {
            setIsDropTargeted(false);
          } else if (payload.type === 'drop') {
            setIsDropTargeted(false);
            const dropped = payload.paths ?? [];
            if (dropped.length > 0) {
              handleDropRef.current(dropped);
            }
          }
        })
        .then((fn) => {
          if (disposed) fn();
          else unlisten = fn;
        })
        .catch(() => {});
    } catch {
      // ignore outside Tauri webview (e.g. vite dev in browser)
    }
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, []);

  const parts = path.split('/').filter(Boolean);
  const destination = account ? remoteDisplayPath(account, path) : '';
  const allShownSelected = shown.length > 0 && shown.every((item) => selected.includes(item.id));

  const extractArchiveSelection = (sessionId: string, ids: string[]) => {
    const archiveItem = openedArchive;
    const currentAcc = account;
    if (!archiveItem || !currentAcc) return;
    void (async () => {
      try {
        const destination = await api.pickDownloadFolder(settings.defaultDownloadDir);
        if (!destination) return;
        const conflicts = await api.archiveCheckConflicts(sessionId, ids, destination);
        let allowOverwrite = false;
        if (conflicts > 0) {
          const choice = await onConflict([archiveItem.name], `${conflicts} files already exist in ${destination}`);
          if (choice === 'cancel') return;
          allowOverwrite = choice === 'replace';
        }
        const idx = archiveItem.remotePath.lastIndexOf('/');
        const parentPath = idx >= 0 ? archiveItem.remotePath.slice(0, idx) : '';
        await api.archiveExtract({
          sessionId,
          selectedIds: ids,
          destinationDir: destination,
          allowOverwrite,
          accountId: currentAcc.id,
          remoteName: currentAcc.remoteName,
          providerId: currentAcc.provider,
          archivePath: archiveItem.remotePath,
          archiveParentPath: parentPath,
        });
        onToast(t('archiveExtractionEnqueued'));
      } catch (e) {
        setError(errorMessage(e));
      }
    })();
  };

  const previewModal = previewSession ? (
    <CloudPreviewModal
      items={previewSession.items}
      initialIndex={previewSession.initialIndex}
      language={settings.language}
      onClose={() => setPreviewSession(null)}
      onDownloadOriginal={(previewItem) => {
        if (previewSession.archiveSessionId) {
          extractArchiveSelection(previewSession.archiveSessionId, [previewItem.id]);
          return;
        }
        const found = items.find((i) => i.id === previewItem.id);
        if (found) void downloadSingleItem(found);
      }}
    />
  ) : null;

  if (openedArchive) {
    const parentCrumbs = [
      { id: '__root__', label: account?.displayName ?? (ru ? 'Хранилище' : 'Storage') },
      ...parts.map((label, idx) => ({
        id: parts.slice(0, idx + 1).join('/'),
        label,
      })),
    ];
    return (
      <main className="page">
        <section className="bento-card panel">
          <ArchiveBrowserView
            target={{
              kind: 'cloud',
              accountId,
              remotePath: openedArchive.remotePath,
              name: openedArchive.name,
              sizeBytes: openedArchive.sizeBytes,
              modifiedAt: openedArchive.modifiedAt,
            }}
            archiveName={openedArchive.name}
            knownSize={openedArchive.sizeBytes}
            language={settings.language}
            parentBreadcrumbs={parentCrumbs}
            onSelectParentBreadcrumb={(crumb) => {
              setOpenedArchive(null);
              setPath(crumb.id === '__root__' ? '' : crumb.id);
            }}
            onExitArchive={() => setOpenedArchive(null)}
            onDownloadEntireArchive={() => {
              const target = openedArchive;
              setOpenedArchive(null);
              void downloadSingleItem(target);
            }}
            onExtractSelection={extractArchiveSelection}
            onPreviewArchiveEntry={openPreviewForArchiveEntry}
            isPreviewActive={previewSession !== null}
          />
        </section>
        {previewModal}
      </main>
    );
  }

  return (
    <main className="page">
      <section className={`bento-card panel storage-panel ${isDropTargeted ? 'storage-drop-target' : ''}`}>
        {isDropTargeted && (
          <div className="storage-drop-overlay" aria-hidden="true">
            <div className="storage-drop-badge">
              <Upload size={16} />
              <span>{t('dropToUpload', { destination })}</span>
            </div>
          </div>
        )}
        <div className="toolbar">
          <ProviderIcon provider={account?.provider} size={20} />
          <select
            aria-label={t('storages')}
            value={accountId}
            onChange={(e) => onAccount(e.target.value)}
          >
            {accounts.map((a) => (
              <option key={a.id} value={a.id}>
                {a.displayName}
              </option>
            ))}
          </select>
          <button onClick={() => setRefresh((n) => n + 1)}>
            {ru ? 'Обновить' : 'Refresh'}
          </button>
          <button disabled={busy || !account} onClick={() => void startUpload(true)}>
            {t('uploadFiles')}
          </button>
          <button disabled={busy || !account} onClick={() => void startUpload(false)}>
            {t('uploadFolder')}
          </button>
          <button
            disabled={!activePreviewCandidate || loading}
            title={t('preview')}
            aria-label={t('preview')}
            onClick={() => activePreviewCandidate && openPreviewForItem(activePreviewCandidate)}
          >
            <Eye size={15} />
          </button>
          <button
            className="primary"
            disabled={!selected.length || busy || loading}
            onClick={() => void download()}
          >
            {t('download')} ({selected.length})
          </button>
        </div>
        <div className="breadcrumbs">
          {path && (
            <button
              type="button"
              className="round-button sm"
              title={t('upOneLevel')}
              aria-label={t('upOneLevel')}
              onClick={() => setPath(parts.slice(0, -1).join('/'))}
            >
              <CornerLeftUp size={13} />
            </button>
          )}
          <button className="text-button" onClick={() => setPath('')}>
            {account?.displayName}
          </button>
          {parts.map((p, i) => (
            <span key={i}>
              {' / '}
              <button
                className="text-button"
                onClick={() => setPath(parts.slice(0, i + 1).join('/'))}
              >
                {p}
              </button>
            </span>
          ))}
        </div>
        <small className="muted">
          {t('uploadDestination')}: {destination}
        </small>
        <div className="toolbar">
          <input
            placeholder={ru ? 'Фильтр по имени' : 'Filter by name'}
            value={filter}
            onChange={(e) => setFilter(e.target.value)}
          />
          <small>
            {shown.length} {ru ? 'элементов' : 'items'}
          </small>
        </div>
        {loading ? (
          <p>{t('checking')}</p>
        ) : error ? (
          <div role="alert">
            <p className="error-text">
              {error} {remaining > 0 && `(${remaining}s)`}
            </p>
            <button disabled={remaining > 0} onClick={() => setRefresh((n) => n + 1)}>
              {ru ? 'Повторить' : 'Retry'}
            </button>{' '}
            <button onClick={onSettings}>
              {ru ? 'Проверить соединение' : 'Check connection'}
            </button>
          </div>
        ) : !shown.length ? (
          <p className="muted">{t('empty')}</p>
        ) : (
          <div className="table-wrap">
            <table>
              <thead>
                <tr>
                  <th>
                    <input
                      type="checkbox"
                      aria-label={ru ? 'Выбрать все' : 'Select all'}
                      checked={allShownSelected}
                      onChange={(e) =>
                        setSelected((s) =>
                          e.target.checked
                            ? Array.from(new Set([...s, ...shown.map((i) => i.id)]))
                            : s.filter((id) => !shown.some((i) => i.id === id)),
                        )
                      }
                    />
                  </th>
                  <th>{ru ? 'Имя' : 'Name'}</th>
                  <th>{ru ? 'Изменён' : 'Modified'}</th>
                  <th>{ru ? 'Размер' : 'Size'}</th>
                </tr>
              </thead>
              <tbody>
                {shown.map((i) => (
                  <tr
                    key={i.id}
                    className={focusedId === i.id ? 'row-focused' : undefined}
                    onClick={() => {
                      setFocusedId(i.id);
                      toggle(i.id);
                    }}
                    onDoubleClick={() => {
                      if (i.isDirectory) setPath(i.remotePath);
                      else if (isZipArchiveName(i.name, i.isDirectory)) setOpenedArchive(i);
                      else if (isPreviewableName(i.name)) openPreviewForItem(i);
                    }}
                    onContextMenu={(e) => {
                      e.preventDefault();
                      setFocusedId(i.id);
                      setContextMenu({ item: i, x: e.clientX, y: e.clientY });
                    }}
                  >
                    <td>
                      <input
                        type="checkbox"
                        checked={selected.includes(i.id)}
                        onClick={(e) => e.stopPropagation()}
                        onChange={() => toggle(i.id)}
                        aria-label={i.name}
                      />
                    </td>
                    <td>
                      {i.isDirectory ? (
                        '📁'
                      ) : isZipArchiveName(i.name, i.isDirectory) ? (
                        <span className="zip-inline-icon">
                          <Archive size={14} /> ZIP
                        </span>
                      ) : (
                        '📄'
                      )}{' '}
                      {i.name}
                    </td>
                    <td>{formatRelativeDate(i.modifiedAt, settings.language)}</td>
                    <td>{i.isDirectory ? '—' : formatBytes(i.sizeBytes)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>
      {contextMenu && (
        <div
          className="preview-context-menu"
          style={{ left: contextMenu.x, top: contextMenu.y }}
          role="menu"
          onClick={(e) => e.stopPropagation()}
        >
          {isZipArchiveName(contextMenu.item.name, contextMenu.item.isDirectory) && (
            <button
              type="button"
              role="menuitem"
              onClick={() => {
                const target = contextMenu.item;
                setContextMenu(null);
                setOpenedArchive(target);
              }}
            >
              <Archive size={14} /> {t('openArchive')}
            </button>
          )}
          {!contextMenu.item.isDirectory && isPreviewableName(contextMenu.item.name) && (
            <button
              type="button"
              role="menuitem"
              onClick={() => openPreviewForItem(contextMenu.item)}
            >
              <Eye size={14} /> {t('preview')}
            </button>
          )}
          {contextMenu.item.isDirectory && (
            <button
              type="button"
              role="menuitem"
              onClick={() => {
                setPath(contextMenu.item.remotePath);
                setContextMenu(null);
              }}
            >
              {t('openItem')}
            </button>
          )}
          <button
            type="button"
            role="menuitem"
            onClick={() => {
              const target = contextMenu.item;
              setContextMenu(null);
              void downloadSingleItem(target);
            }}
          >
            {isZipArchiveName(contextMenu.item.name, contextMenu.item.isDirectory)
              ? t('downloadEntireArchive')
              : t('download')}
          </button>
        </div>
      )}
      {previewModal}
      {planRequest && <CloudPlanDialog
        accountId={accountId}
        request={planRequest}
        language={settings.language}
        onClose={() => setPlanRequest(null)}
        onConfirm={(entries) => queue(planRequest.destination, entries, true)}
      />}
    </main>
  );
}

function CloudPlanDialog({ accountId, request, language, onClose, onConfirm }: {
  accountId: string;
  request: PlanRequest;
  language: AppSettings['language'];
  onClose: () => void;
  onConfirm: (entries: CloudPlanEntry[]) => Promise<boolean>;
}) {
  const t = createTranslator(language);
  const [entries, setEntries] = useState<CloudPlanEntry[] | null>(null);
  const [excluded, setExcluded] = useState(new Set<string>());
  const [free, setFree] = useState<number | null>(null);
  const [failure, setFailure] = useState('');
  const [saving, setSaving] = useState(false);
  useEffect(() => {
    const controller = new AbortController();
    const signal = controller.signal;
    const listing = (path: string) => api.listDirectory(accountId, path).then((result) => result.items);
    Promise.all([
      scanCloudDownloadPlan(request.roots, listing, signal),
      api.localFreeSpace(request.destination).catch(() => null),
    ]).then(([plan, available]) => {
      if (signal.aborted) return;
      setFree(available);
      setEntries(plan);
    }).catch((error: unknown) => {
      if (signal.aborted) return;
      setFailure(error instanceof Error && (error.message === 'invalid-plan' || error.name === 'TimeoutError')
        ? t('cloudPlanError') : errorMessage(error));
    });
    return () => controller.abort();
  }, [accountId, language, request]);

  const selection = entries ? selectedCloudPlanEntries(entries, excluded) : [];
  const size = cloudPlanBytes(selection);
  const fileCount = selection.filter(({ item }) => !item.isDirectory).length;
  const canDownload = selection.length > 0 && cloudPlanFits(size, free);
  async function confirm() {
    setSaving(true);
    setFailure('');
    try {
      if (await onConfirm(selection)) onClose();
    } catch (error) {
      setFailure(errorMessage(error));
    } finally {
      setSaving(false);
    }
  }
  return (
    <div className="modal-backdrop" onKeyDown={(event) => {
      if (event.key === 'Escape' && !saving) onClose();
    }}>
      <section className="modal" role="dialog" aria-modal="true" aria-labelledby="cloud-plan-title">
        <h2 id="cloud-plan-title">{t('cloudPlanTitle')}</h2>
        <p className="path">{request.destination}</p>
        {failure && <p className="error-text" role="alert">{failure}</p>}
        {entries ? <>
          <p>{t('cloudPlanFiles', { count: fileCount })}</p>
          <p>{t('cloudPlanSize')}{' '}{size === null ? '—' : formatBytes(size)}</p>
          <p>{t('cloudPlanSpace')}{' '}{free === null ? '—' : formatBytes(free)}</p>
          {!canDownload && selection.length > 0 && <p role="status">{t('cloudPlanCapacityError')}</p>}
          <ul className="conflict-list">
            {entries.map((entry) => {
              const parentExcluded = excludedFromCloudPlan(entry, excluded, true);
              return <li key={entry.relativePath} style={{ paddingInlineStart: (entry.parts.length - 1) * 13 }}>
                <label className="inline-check">
                  <input type="checkbox" checked={!parentExcluded && !excluded.has(entry.relativePath)}
                    disabled={saving || parentExcluded} onChange={(event) => {
                      const checked = event.target.checked;
                      setExcluded((current) => {
                        const next = new Set(current);
                        if (checked) next.delete(entry.relativePath);
                        else next.add(entry.relativePath);
                        return next;
                      });
                    }} />
                  {' '}{entry.item.isDirectory ? '📁' : '📄'} {entry.item.name}
                </label>
              </li>;
            })}
          </ul>
        </> : !failure && <p role="status">{t('checking')}</p>}
        <div className="modal-actions">
          <button autoFocus disabled={saving} onClick={onClose}>{t('cancel')}</button>
          <button className="primary" disabled={!canDownload || saving} onClick={() => void confirm()}>{t('download')}</button>
        </div>
      </section>
    </div>
  );
}
