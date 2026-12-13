import { ProviderIcon } from '../components/ProviderIcon';
import { useCallback, useEffect, useRef, useState } from 'react';
import { ask, open } from '@tauri-apps/plugin-dialog';
import { api } from '../api/tauri';
import { errorMessage } from '../components/RenameAccountModal';
import { createTranslator, resolveLanguage } from '../i18n/translations';
import { formatBytes, formatRelativeDate } from '../utils/format';
import type { AccountDto, AppSettings, DownloadJobDto, StorageItemDto } from '../types/ipc';

function localItemName(path: string): string {
  return path.split(/[\\/]/).filter(Boolean).pop() ?? path;
}

function remoteDisplayPath(account: AccountDto, path: string): string {
  if (account.remoteName) {
    return path ? `${account.remoteName}:${path}` : `${account.remoteName}:`;
  }
  return path ? `${account.displayName}/${path}` : account.displayName;
}

export function StorageBrowserView({
  accountId,
  accounts,
  settings,
  jobs,
  onAccount,
  onSettings,
  onConflict,
  onToast,
}: {
  accountId: string;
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
  const [path, setPath] = useState('');
  const [items, setItems] = useState<StorageItemDto[]>([]);
  const [selected, setSelected] = useState<string[]>([]);
  const [filter, setFilter] = useState('');
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState('');
  const [remaining, setRemaining] = useState(0);
  const [refresh, setRefresh] = useState(0);
  const [busy, setBusy] = useState(false);
  const loadSequence = useRef(0);
  const seenUploads = useRef<Set<string>>(new Set());
  const previousAccount = useRef(accountId);
  const account = accounts.find((a) => a.id === accountId);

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
    setPath('');
    setSelected([]);
  }, [accountId]);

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

  const toggle = (id: string) =>
    setSelected((s) => (s.includes(id) ? s.filter((x) => x !== id) : [...s, id]));

  async function download() {
    setBusy(true);
    try {
      const chosen = items.filter((i) => selected.includes(i.id));
      const dir = await api.pickFolder(settings.defaultDownloadDir);
      if (!dir) return;
      const sep = dir.includes('\\') ? '\\' : '/';
      const paths = chosen.map((i) => `${dir.replace(/[\\/]+$/, '')}${sep}${i.name}`);
      const exists = await api.checkPathsExist(paths);
      let choice: 'cancel' | 'skip' | 'replace' | 'none' =
        settings.overwriteBehavior === 'ask' ? 'none' : settings.overwriteBehavior;
      if (exists.some(Boolean) && settings.overwriteBehavior === 'ask')
        choice = await onConflict(paths.filter((_, i) => exists[i]));
      if (choice === 'cancel') return;
      const picked = chosen.filter((_, i) => choice !== 'skip' || !exists[i]);
      if (!picked.length) return;
      await api.enqueueRcloneDownloads({
        accountId,
        destinationDir: dir,
        items: picked.map(({ remotePath, name, isDirectory, sizeBytes }) => ({
          remotePath,
          name,
          isDirectory,
          sizeBytes,
        })),
        allowOverwrite: choice === 'replace',
      });
      setSelected([]);
      onToast(ru ? 'Загрузка добавлена' : 'Download enqueued');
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
    const existingNames = new Set(items.map((i) => i.name));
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
        files,
        destinationAccount,
        parentPath,
        existingNames,
        destination,
      );
    } catch (e) {
      setError(errorMessage(e));
    }
  }

  async function enqueueUploads(
    paths: string[],
    areFiles: boolean,
    destinationAccount: AccountDto,
    parentPath: string,
    existingNames: Set<string>,
    destination: string,
  ) {
    setBusy(true);
    try {
      const conflicting = paths.filter((p) => existingNames.has(localItemName(p)));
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
      const items = paths
        .filter((p) => !areFiles || choice !== 'skip' || !existingNames.has(localItemName(p)))
        .map((localPath) => {
          const name = localItemName(localPath);
          return {
            localPath,
            allowOverwrite: choice === 'replace' && existingNames.has(name),
          };
        });
      if (!items.length) return;
      await api.enqueueUploads({
        accountId: destinationAccount.id,
        remoteParentPath: parentPath,
        items,
      });
      onToast(
        t('uploadQueued', {
          count: items.length,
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

  const parts = path.split('/').filter(Boolean);
  const destination = account ? remoteDisplayPath(account, path) : '';

  return (
    <main className="page">
      <section className="bento-card panel">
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
          <button disabled={!path} onClick={() => setPath(parts.slice(0, -1).join('/'))}>
            {t('back')}
          </button>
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
            className="primary"
            disabled={!selected.length || busy}
            onClick={() => void download()}
          >
            {t('download')} ({selected.length})
          </button>
        </div>
        <div className="breadcrumbs">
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
                      checked={shown.length > 0 && shown.every((i) => selected.includes(i.id))}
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
                    onClick={() => toggle(i.id)}
                    onDoubleClick={() => {
                      if (i.isDirectory) setPath(i.remotePath);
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
                      {i.isDirectory ? '📁' : '📄'} {i.name}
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
    </main>
  );
}
