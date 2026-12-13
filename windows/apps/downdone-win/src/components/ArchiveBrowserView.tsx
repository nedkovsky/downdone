import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  Archive,
  AlertTriangle,
  ArrowDown,
  ArrowUp,
  ChevronLeft,
  Download,
  Eye,
  File as FileIcon,
  Folder,
  Link2,
  Lock,
  RefreshCw,
  Search,
  X,
} from 'lucide-react';
import { api } from '../api/tauri';
import { errorMessage } from './RenameAccountModal';
import { createTranslator, resolveLanguage } from '../i18n/translations';
import type {
  ArchiveEntryDto,
  ArchiveOpenDto,
  ArchiveSelectionSummaryDto,
  ArchiveTargetDto,
  Language,
} from '../types/ipc';
import {
  ARCHIVE_ENCODINGS,
  archiveEntryTypeLabel,
  sortArchiveEntries,
  type ArchiveSortField,
} from '../utils/archive';
import { formatBytes, formatRelativeDate } from '../utils/format';
import { isPreviewableName } from '../utils/preview';

export interface ArchiveBreadcrumbParent {
  id: string;
  label: string;
}

export function ArchiveBrowserView({
  target,
  archiveName,
  knownSize,
  language,
  parentBreadcrumbs,
  onSelectParentBreadcrumb,
  onExitArchive,
  onDownloadEntireArchive,
  onExtractSelection,
  onPreviewArchiveEntry,
  isPreviewActive = false,
}: {
  target: ArchiveTargetDto;
  archiveName: string;
  knownSize: number | null;
  language: Language;
  parentBreadcrumbs: ArchiveBreadcrumbParent[];
  onSelectParentBreadcrumb: (crumb: ArchiveBreadcrumbParent) => void;
  onExitArchive: () => void;
  onDownloadEntireArchive: () => void;
  onExtractSelection: (sessionId: string, selectedIds: string[]) => void;
  onPreviewArchiveEntry?: (sessionId: string, entry: ArchiveEntryDto, visibleEntries: ArchiveEntryDto[]) => void;
  isPreviewActive?: boolean;
}) {
  const t = createTranslator(language);
  const ru = resolveLanguage(language) === 'ru';

  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [unsupported, setUnsupported] = useState<{ size: number | null; reason: string } | null>(null);
  const [session, setSession] = useState<Extract<ArchiveOpenDto, { kind: 'open' }> | null>(null);
  const [currentFolder, setCurrentFolder] = useState('');
  const [entries, setEntries] = useState<ArchiveEntryDto[]>([]);
  const [selectedIds, setSelectedIds] = useState<string[]>([]);
  const [focusedId, setFocusedId] = useState<string | null>(null);
  const [searchQuery, setSearchQuery] = useState('');
  const [sortField, setSortField] = useState<ArchiveSortField>('name');
  const [sortAsc, setSortAsc] = useState(true);
  const [encoding, setEncoding] = useState('auto');
  const [summary, setSummary] = useState<ArchiveSelectionSummaryDto>({
    selectedFileCount: 0,
    totalFileCount: 0,
    compressedBytes: 0,
    uncompressedBytes: 0,
    selectedFolderCount: 0,
  });
  const [contextMenu, setContextMenu] = useState<{ entry: ArchiveEntryDto; x: number; y: number } | null>(null);
  const openSeq = useRef(0);
  const sessionIdRef = useRef<string | null>(null);

  const openNow = useCallback(async (encOverride?: string) => {
    const seq = ++openSeq.current;
    setLoading(true);
    setError('');
    setUnsupported(null);
    if (sessionIdRef.current) {
      const prevId = sessionIdRef.current;
      sessionIdRef.current = null;
      void api.archiveClose(prevId);
    }
    setSession(null);
    setEntries([]);
    setSelectedIds([]);
    setCurrentFolder('');
    setSearchQuery('');

    try {
      const result = await api.archiveOpen(target, encOverride ?? encoding);
      if (seq !== openSeq.current) {
        if (result.kind === 'open') void api.archiveClose(result.sessionId);
        return;
      }
      if (result.kind === 'unsupported') {
        setUnsupported({ size: result.size ?? knownSize, reason: result.reason });
      } else {
        sessionIdRef.current = result.sessionId;
        setSession(result);
        setEncoding(result.encoding);
        setEntries(result.rootEntries);
        setSummary({
          selectedFileCount: 0,
          totalFileCount: result.totalFileCount,
          compressedBytes: 0,
          uncompressedBytes: 0,
          selectedFolderCount: 0,
        });
      }
    } catch (e) {
      if (seq !== openSeq.current) return;
      setError(errorMessage(e));
    } finally {
      if (seq === openSeq.current) setLoading(false);
    }
  }, [encoding, knownSize, target]);

  useEffect(() => {
    void openNow('auto');
    return () => {
      openSeq.current += 1;
      void api.archiveCancelOpen();
      if (sessionIdRef.current) {
        void api.archiveClose(sessionIdRef.current);
        sessionIdRef.current = null;
      }
    };
  }, [target]);

  useEffect(() => {
    if (!session) return;
    let active = true;
    const trimmed = searchQuery.trim();
    const run = trimmed
      ? api.archiveSearch(session.sessionId, trimmed)
      : api.archiveListDir(session.sessionId, currentFolder);
    void run
      .then((rows) => {
        if (active) setEntries(rows);
      })
      .catch((e) => {
        if (active) setError(errorMessage(e));
      });
    return () => {
      active = false;
    };
  }, [session, currentFolder, searchQuery]);

  useEffect(() => {
    if (!session) return;
    let active = true;
    void api
      .archiveSelectionSummary(session.sessionId, selectedIds)
      .then((s) => {
        if (active) setSummary(s);
      })
      .catch(() => {});
    return () => {
      active = false;
    };
  }, [session, selectedIds]);

  useEffect(() => {
    const closeMenu = () => setContextMenu(null);
    window.addEventListener('click', closeMenu);
    return () => window.removeEventListener('click', closeMenu);
  }, []);

  const sortedEntries = useMemo(
    () => sortArchiveEntries(entries, sortField, sortAsc),
    [entries, sortField, sortAsc],
  );

  const previewCandidate =
    sortedEntries.find((e) => e.id === focusedId && !e.isDirectory && isPreviewableName(e.name)) ??
    sortedEntries.find((e) => selectedIds.includes(e.id) && !e.isDirectory && isPreviewableName(e.name)) ??
    null;

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (isPreviewActive) return;
      const activeTag = (document.activeElement as HTMLElement | null)?.tagName;
      const isEditable =
        activeTag === 'INPUT' ||
        activeTag === 'TEXTAREA' ||
        activeTag === 'SELECT' ||
        (document.activeElement as HTMLElement | null)?.isContentEditable;
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'a' && sortedEntries.length > 0) {
        if (!isEditable) {
          e.preventDefault();
          setSelectedIds(sortedEntries.map((item) => item.id));
        }
      } else if (e.code === 'Space' && !e.ctrlKey && !e.metaKey && !e.altKey) {
        if (!isEditable && session && onPreviewArchiveEntry && previewCandidate) {
          e.preventDefault();
          onPreviewArchiveEntry(session.sessionId, previewCandidate, sortedEntries);
        }
      } else if (e.key === 'Escape') {
        if (contextMenu) setContextMenu(null);
        else if (searchQuery) setSearchQuery('');
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [contextMenu, isPreviewActive, onPreviewArchiveEntry, previewCandidate, searchQuery, session, sortedEntries]);

  const folderParts = currentFolder.split('/').filter(Boolean);
  const allVisibleSelected =
    sortedEntries.length > 0 && sortedEntries.every((e) => selectedIds.includes(e.id));

  const goUp = () => {
    if (searchQuery.trim()) {
      setSearchQuery('');
      return;
    }
    if (!currentFolder) {
      onExitArchive();
      return;
    }
    setSelectedIds([]);
    setCurrentFolder(folderParts.slice(0, -1).join('/'));
  };

  const toggleSelect = (id: string) => {
    setSelectedIds((prev) =>
      prev.includes(id) ? prev.filter((x) => x !== id) : [...prev, id],
    );
  };

  const handleSortHeader = (field: ArchiveSortField) => {
    if (sortField === field) {
      setSortAsc((a) => !a);
    } else {
      setSortField(field);
      setSortAsc(true);
    }
  };

  return (
    <div className="archive-browser-shell">
      <div className="toolbar archive-toolbar">
        <button onClick={goUp} title={t('back')} aria-label={t('back')}>
          <ChevronLeft size={16} />
        </button>
        <div className="breadcrumbs archive-breadcrumbs">
          {parentBreadcrumbs.map((crumb, idx) => (
            <span key={crumb.id}>
              {idx > 0 && ' / '}
              <button
                className="text-button"
                onClick={() => onSelectParentBreadcrumb(crumb)}
              >
                {crumb.label}
              </button>
            </span>
          ))}
          <span>{' / '}</span>
          <button
            className="text-button archive-crumb-zip"
            onClick={() => {
              setSearchQuery('');
              setSelectedIds([]);
              setCurrentFolder('');
            }}
          >
            <Archive size={14} /> {archiveName}
          </button>
          {folderParts.map((part, idx) => (
            <span key={idx}>
              {' / '}
              <button
                className="text-button"
                onClick={() => {
                  setSearchQuery('');
                  setSelectedIds([]);
                  setCurrentFolder(folderParts.slice(0, idx + 1).join('/'));
                }}
              >
                {part}
              </button>
            </span>
          ))}
        </div>
        <div className="archive-header-actions">
          {session && (
            <>
              <select
                aria-label={ru ? 'Кодировка' : 'Encoding'}
                value={encoding}
                onChange={(e) => {
                  const nextEnc = e.target.value;
                  setEncoding(nextEnc);
                  void api
                    .archiveRedecodeEncoding(session.sessionId, nextEnc, currentFolder)
                    .then(([eff, rows]) => {
                      setEncoding(eff);
                      setEntries(rows);
                      setSelectedIds([]);
                    })
                    .catch((err) => setError(errorMessage(err)));
                }}
              >
                {ARCHIVE_ENCODINGS.map((opt) => (
                  <option key={opt.value} value={opt.value}>
                    {opt.label}
                  </option>
                ))}
              </select>
              <button onClick={() => void openNow(encoding)} title={ru ? 'Обновить' : 'Refresh'}>
                <RefreshCw size={15} />
              </button>
            </>
          )}
          <button onClick={onDownloadEntireArchive}>
            <Download size={14} /> {ru ? 'Скачать архив целиком' : 'Download entire archive'}
          </button>
        </div>
      </div>

      {loading ? (
        <div className="archive-state-panel">
          <p>{ru ? `Чтение каталога архива «${archiveName}»…` : `Reading archive catalog "${archiveName}"…`}</p>
          {knownSize != null && (
            <small className="muted">
              {ru ? `Размер: ${formatBytes(knownSize)}` : `Size: ${formatBytes(knownSize)}`}
            </small>
          )}
          <div className="toolbar">
            <button
              onClick={() => {
                void api.archiveCancelOpen();
                onExitArchive();
              }}
            >
              {t('cancel')}
            </button>
            <button
              className="primary"
              onClick={() => {
                void api.archiveCancelOpen();
                onExitArchive();
                onDownloadEntireArchive();
              }}
            >
              {ru ? 'Скачать архив целиком' : 'Download entire archive'}
            </button>
          </div>
        </div>
      ) : unsupported ? (
        <div className="archive-state-panel" role="alert">
          <Archive size={28} />
          <h3>{ru ? 'Выборочное чтение архива недоступно' : 'Selective archive reading unavailable'}</h3>
          <p>
            {unsupported.size != null
              ? ru
                ? `Это хранилище не поддерживает выборочное чтение архива. Для продолжения потребуется скачать архив целиком — ${formatBytes(unsupported.size)}.`
                : `This storage does not support selective archive reads. To continue, download the entire archive — ${formatBytes(unsupported.size)}.`
              : ru
                ? 'Это хранилище не поддерживает выборочное чтение архива.'
                : 'This storage does not support selective archive reads.'}
          </p>
          {unsupported.reason && <small className="muted">{unsupported.reason}</small>}
          <div className="toolbar">
            <button onClick={onExitArchive}>{t('cancel')}</button>
            <button
              className="primary"
              onClick={() => {
                onExitArchive();
                onDownloadEntireArchive();
              }}
            >
              {ru ? 'Скачать целиком' : 'Download entire archive'}
            </button>
          </div>
        </div>
      ) : error ? (
        <div className="archive-state-panel" role="alert">
          <AlertTriangle size={28} />
          <p className="error-text">{error}</p>
          <div className="toolbar">
            <button onClick={onExitArchive}>{t('back')}</button>
            <button onClick={() => void openNow(encoding)}>{ru ? 'Повторить' : 'Retry'}</button>
            <button
              className="primary"
              onClick={() => {
                onExitArchive();
                onDownloadEntireArchive();
              }}
            >
              {ru ? 'Скачать архив целиком' : 'Download entire archive'}
            </button>
          </div>
        </div>
      ) : session && (
        <>
          <div className="toolbar archive-search-bar">
            <div className="archive-search-input-wrap">
              <Search size={14} />
              <input
                placeholder={ru ? 'Поиск по всему каталогу архива' : 'Search archive catalog'}
                value={searchQuery}
                onChange={(e) => setSearchQuery(e.target.value)}
              />
              {searchQuery && (
                <button
                  className="text-button"
                  onClick={() => setSearchQuery('')}
                  aria-label={t('cancel')}
                >
                  <X size={13} />
                </button>
              )}
            </div>
            <button
              disabled={!sortedEntries.length}
              onClick={() => setSelectedIds(sortedEntries.map((e) => e.id))}
            >
              {ru ? 'Выбрать всё' : 'Select All'}
            </button>
            <button disabled={!selectedIds.length} onClick={() => setSelectedIds([])}>
              {ru ? 'Снять выделение' : 'Clear'}
            </button>
            {onPreviewArchiveEntry && (
              <button
                disabled={!previewCandidate}
                title={t('preview')}
                onClick={() => previewCandidate && onPreviewArchiveEntry(session.sessionId, previewCandidate, sortedEntries)}
              >
                <Eye size={14} />
              </button>
            )}
          </div>

          {!sortedEntries.length ? (
            <p className="muted archive-empty-state">{t('empty')}</p>
          ) : (
            <div className="table-wrap archive-table-wrap">
              <table>
                <thead>
                  <tr>
                    <th>
                      <input
                        type="checkbox"
                        aria-label={ru ? 'Выбрать все' : 'Select all'}
                        checked={allVisibleSelected}
                        onChange={(e) =>
                          setSelectedIds(
                            e.target.checked ? sortedEntries.map((x) => x.id) : [],
                          )
                        }
                      />
                    </th>
                    <th>
                      <button className="text-button sort-header" onClick={() => handleSortHeader('name')}>
                        {ru ? 'Имя' : 'Name'}{' '}
                        {sortField === 'name' && (sortAsc ? <ArrowUp size={12} /> : <ArrowDown size={12} />)}
                      </button>
                    </th>
                    <th>
                      <button className="text-button sort-header" onClick={() => handleSortHeader('type')}>
                        {ru ? 'Тип' : 'Type'}{' '}
                        {sortField === 'type' && (sortAsc ? <ArrowUp size={12} /> : <ArrowDown size={12} />)}
                      </button>
                    </th>
                    <th>
                      <button className="text-button sort-header" onClick={() => handleSortHeader('size')}>
                        {ru ? 'Размер' : 'Size'}{' '}
                        {sortField === 'size' && (sortAsc ? <ArrowUp size={12} /> : <ArrowDown size={12} />)}
                      </button>
                    </th>
                    <th>
                      <button className="text-button sort-header" onClick={() => handleSortHeader('compressedSize')}>
                        {ru ? 'В архиве' : 'In archive'}{' '}
                        {sortField === 'compressedSize' && (sortAsc ? <ArrowUp size={12} /> : <ArrowDown size={12} />)}
                      </button>
                    </th>
                    <th>
                      <button className="text-button sort-header" onClick={() => handleSortHeader('modified')}>
                        {ru ? 'Изменён' : 'Modified'}{' '}
                        {sortField === 'modified' && (sortAsc ? <ArrowUp size={12} /> : <ArrowDown size={12} />)}
                      </button>
                    </th>
                  </tr>
                </thead>
                <tbody>
                  {sortedEntries.map((entry) => (
                    <tr
                      key={entry.id}
                      className={focusedId === entry.id ? 'row-focused' : undefined}
                      onClick={() => {
                        setFocusedId(entry.id);
                        toggleSelect(entry.id);
                      }}
                      onDoubleClick={() => {
                        if (entry.isDirectory) {
                          setSearchQuery('');
                          setSelectedIds([]);
                          setCurrentFolder(entry.path);
                        } else if (onPreviewArchiveEntry && isPreviewableName(entry.name)) {
                          onPreviewArchiveEntry(session.sessionId, entry, sortedEntries);
                        }
                      }}
                      onContextMenu={(e) => {
                        e.preventDefault();
                        setFocusedId(entry.id);
                        setContextMenu({ entry, x: e.clientX, y: e.clientY });
                      }}
                    >
                      <td>
                        <input
                          type="checkbox"
                          checked={selectedIds.includes(entry.id)}
                          onClick={(e) => e.stopPropagation()}
                          onChange={() => toggleSelect(entry.id)}
                          aria-label={entry.name}
                        />
                      </td>
                      <td>
                        <span className="archive-entry-name">
                          {entry.isDirectory ? (
                            <Folder size={15} />
                          ) : entry.isSymlink ? (
                            <Link2 size={15} />
                          ) : entry.isEncrypted ? (
                            <Lock size={15} />
                          ) : (
                            <FileIcon size={15} />
                          )}
                          <span>{entry.name || entry.path}</span>
                          {searchQuery.trim() && entry.parentPath && (
                            <small className="muted">({entry.parentPath})</small>
                          )}
                          {entry.unsupportedReason && (
                            <span className="archive-warn-badge">{entry.unsupportedReason}</span>
                          )}
                        </span>
                      </td>
                      <td>{archiveEntryTypeLabel(entry)}</td>
                      <td>{entry.isDirectory ? '—' : formatBytes(entry.uncompressedSize)}</td>
                      <td>{entry.isDirectory ? '—' : formatBytes(entry.compressedSize)}</td>
                      <td>{entry.modifiedAt ? formatRelativeDate(entry.modifiedAt, language) : '—'}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}

          <div className="archive-summary-footer">
            <div className="archive-summary-text">
              <strong>
                {ru
                  ? `Выбрано ${summary.selectedFileCount} файлов из ${summary.totalFileCount}`
                  : `Selected ${summary.selectedFileCount} of ${summary.totalFileCount} files`}
              </strong>
              <small className="muted">
                {ru
                  ? `Для скачивания ${formatBytes(summary.compressedBytes)} · После распаковки ${formatBytes(summary.uncompressedBytes)}`
                  : `To download ${formatBytes(summary.compressedBytes)} · After extraction ${formatBytes(summary.uncompressedBytes)}`}
                {session.isZip64 ? ' · ZIP64' : ''}
                {session.loadedFromCache ? (ru ? ' · Из кеша' : ' · Cached') : ''}
              </small>
            </div>
            <div className="archive-footer-actions">
              <button
                disabled={!session.totalFileCount && !sortedEntries.length}
                onClick={() => onExtractSelection(session.sessionId, [])}
              >
                {ru ? 'Скачать всё содержимое' : 'Extract all'}
              </button>
              <button
                className="primary"
                disabled={!selectedIds.length}
                onClick={() => onExtractSelection(session.sessionId, selectedIds)}
              >
                {ru ? 'Скачать выбранное' : 'Extract selected'} ({summary.selectedFileCount})
              </button>
            </div>
          </div>
        </>
      )}

      {contextMenu && session && (
        <div
          className="preview-context-menu"
          style={{ left: contextMenu.x, top: contextMenu.y }}
          role="menu"
          onClick={(e) => e.stopPropagation()}
        >
          {contextMenu.entry.isDirectory ? (
            <>
              <button
                type="button"
                role="menuitem"
                onClick={() => {
                  const p = contextMenu.entry.path;
                  setContextMenu(null);
                  setSearchQuery('');
                  setSelectedIds([]);
                  setCurrentFolder(p);
                }}
              >
                {t('openItem')}
              </button>
              <button
                type="button"
                role="menuitem"
                onClick={() => {
                  const id = contextMenu.entry.id;
                  setContextMenu(null);
                  onExtractSelection(session.sessionId, [id]);
                }}
              >
                {ru ? 'Скачать папку' : 'Extract folder'}
              </button>
            </>
          ) : (
            <>
              {onPreviewArchiveEntry && isPreviewableName(contextMenu.entry.name) && (
                <button
                  type="button"
                  role="menuitem"
                  onClick={() => {
                    const entry = contextMenu.entry;
                    setContextMenu(null);
                    onPreviewArchiveEntry(session.sessionId, entry, sortedEntries);
                  }}
                >
                  <Eye size={14} /> {t('preview')}
                </button>
              )}
              <button
                type="button"
                role="menuitem"
                onClick={() => {
                  const id = contextMenu.entry.id;
                  setContextMenu(null);
                  const targets = selectedIds.includes(id) ? selectedIds : [id];
                  onExtractSelection(session.sessionId, targets);
                }}
              >
                {ru ? 'Скачать выбранное' : 'Extract selected'}
              </button>
            </>
          )}
          <button
            type="button"
            role="menuitem"
            onClick={() => {
              setContextMenu(null);
              onExtractSelection(session.sessionId, []);
            }}
          >
            {ru ? 'Скачать всё содержимое' : 'Extract all'}
          </button>
          <button
            type="button"
            role="menuitem"
            onClick={() => {
              setContextMenu(null);
              onDownloadEntireArchive();
            }}
          >
            {ru ? 'Скачать архив целиком' : 'Download entire archive'}
          </button>
        </div>
      )}
    </div>
  );
}
