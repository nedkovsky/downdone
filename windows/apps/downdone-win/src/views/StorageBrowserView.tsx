import { useEffect, useState } from 'react';
import { ProviderIcon } from '../components/ProviderIcon';
import { api } from '../api/tauri';
import { errorMessage } from '../components/RenameAccountModal';
import { createTranslator, resolveLanguage } from '../i18n/translations';
import type { AccountDto, AppSettings, StorageItemDto } from '../types/ipc';
import {
  type CloudPlanEntry,
  cloudPlanBytes,
  cloudPlanFits,
  excludedFromCloudPlan,
  scanCloudDownloadPlan,
  selectedCloudPlanEntries,
} from '../utils/cloudDownloadPlan';
import { formatBytes, formatRelativeDate } from '../utils/format';

interface StorageBrowserProps {
  accountId: string;
  initialPath?: string;
  accounts: AccountDto[];
  settings: AppSettings;
  onAccount: (id: string) => void;
  onSettings: () => void;
  onConflict: (paths: string[]) => Promise<'cancel' | 'skip' | 'replace'>;
  onToast: (message: string) => void;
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
  accountId, initialPath = '', accounts, settings, onAccount, onSettings, onConflict, onToast,
}: StorageBrowserProps) {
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

  useEffect(() => {
    let current = true;
    setLoading(true);
    setError('');
    setSelected([]);
    api.listDirectory(accountId, path).then((listing) => {
      if (!current) return;
      setItems(listing.items);
      setRemaining(0);
    }).catch((error: unknown) => {
      if (!current) return;
      setError(errorMessage(error));
      setItems([]);
      setRemaining(typeof error === 'object' && error !== null && 'retryAfterSeconds' in error
        ? Number(error.retryAfterSeconds) || 0 : 0);
    }).finally(() => {
      if (current) setLoading(false);
    });
    return () => { current = false; };
  }, [accountId, path, refresh]);

  useEffect(() => {
    if (!remaining) return;
    const timer = window.setTimeout(() => setRemaining((n) => Math.max(0, n - 1)), 1000);
    return () => clearTimeout(timer);
  }, [remaining]);

  const shown = items
    .filter((item) => item.name.toLocaleLowerCase().includes(filter.toLocaleLowerCase()))
    .sort((a, b) => Number(b.isDirectory) - Number(a.isDirectory) || a.name.localeCompare(b.name));
  const toggle = (id: string) => setSelected((ids) => ids.includes(id)
    ? ids.filter((other) => other !== id) : [...ids, id]);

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
    } catch (error) {
      setError(errorMessage(error));
    } finally {
      setBusy(false);
    }
  }

  const parts = path.split('/').filter(Boolean);
  const accountName = accounts.find((account) => account.id === accountId)?.displayName;
  const allShownSelected = shown.length > 0 && shown.every((item) => selected.includes(item.id));

  return (
    <main className="page">
      <section className="bento-card panel">
        <div className="toolbar">
          <ProviderIcon provider={accounts.find((account) => account.id === accountId)?.provider} size={20} />
          <select aria-label={t('storages')} value={accountId} onChange={(event) => onAccount(event.target.value)}>
            {accounts.map((account) => <option key={account.id} value={account.id}>{account.displayName}</option>)}
          </select>
          <button disabled={!path} onClick={() => setPath(parts.slice(0, -1).join('/'))}>{t('back')}</button>
          <button onClick={() => setRefresh((value) => value + 1)}>{ru ? 'Обновить' : 'Refresh'}</button>
          <button className="primary" disabled={!selected.length || busy || loading} onClick={() => void download()}>
            {t('download')} ({selected.length})
          </button>
        </div>
        <div className="breadcrumbs">
          <button className="text-button" onClick={() => setPath('')}>{accountName}</button>
          {parts.map((part, index) => (
            <span key={index}> / <button className="text-button" onClick={() => setPath(parts.slice(0, index + 1).join('/'))}>{part}</button></span>
          ))}
        </div>
        <div className="toolbar">
          <input placeholder={ru ? 'Фильтр по имени' : 'Filter by name'} value={filter} onChange={(event) => setFilter(event.target.value)} />
          <small>{shown.length} {ru ? 'элементов' : 'items'}</small>
        </div>
        {loading ? <p>{t('checking')}</p> : error ? (
          <div role="alert">
            <p className="error-text">{error} {remaining > 0 && `(${remaining}s)`}</p>
            <button disabled={remaining > 0} onClick={() => setRefresh((value) => value + 1)}>{ru ? 'Повторить' : 'Retry'}</button>
            <button onClick={onSettings}>{ru ? 'Проверить соединение' : 'Check connection'}</button>
          </div>
        ) : !shown.length ? <p className="muted">{t('empty')}</p> : (
          <div className="table-wrap">
            <table>
              <thead>
                <tr>
                  <th><input
                    type="checkbox"
                    aria-label={ru ? 'Выбрать все' : 'Select all'}
                    checked={allShownSelected}
                    onChange={(event) => {
                      const checked = event.target.checked;
                      setSelected((ids) => checked
                        ? Array.from(new Set([...ids, ...shown.map((item) => item.id)]))
                        : ids.filter((id) => !shown.some((item) => item.id === id)));
                    }}
                  /></th>
                  <th>{ru ? 'Имя' : 'Name'}</th>
                  <th>{ru ? 'Изменён' : 'Modified'}</th>
                  <th>{ru ? 'Размер' : 'Size'}</th>
                </tr>
              </thead>
              <tbody>{shown.map((item) => (
                <tr key={item.id} onClick={() => toggle(item.id)} onDoubleClick={() => {
                  if (item.isDirectory) setPath(item.remotePath);
                }}>
                  <td><input type="checkbox" checked={selected.includes(item.id)} onClick={(event) => event.stopPropagation()} onChange={() => toggle(item.id)} aria-label={item.name} /></td>
                  <td>{item.isDirectory ? '📁' : '📄'} {item.name}</td>
                  <td>{formatRelativeDate(item.modifiedAt, settings.language)}</td>
                  <td>{item.isDirectory ? '—' : formatBytes(item.sizeBytes)}</td>
                </tr>
              ))}</tbody>
            </table>
          </div>
        )}
      </section>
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
