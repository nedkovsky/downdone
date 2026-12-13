import { useCallback, useEffect, useState } from 'react';
import { Archive, ChevronRight, Eye, File, Folder, HardDrive, RefreshCw } from 'lucide-react';
import { ask } from '@tauri-apps/plugin-dialog';
import { api } from '../api/tauri';
import { ArchiveBrowserView } from '../components/ArchiveBrowserView';
import { CloudPreviewModal, type PreviewModalItem } from '../components/CloudPreviewModal';
import { errorMessage } from '../components/RenameAccountModal';
import { createTranslator, resolveLanguage } from '../i18n/translations';
import type { Language, LocalDisk, LocalDirectoryEntry } from '../types/ipc';
import { formatBytes } from '../utils/format';
import { isZipArchiveName } from '../utils/archive';
import { buildPreviewQueue, isPreviewableName } from '../utils/preview';

interface Location {
  disk: LocalDisk;
  parts: string[];
}

export function LocalDisksView({ language }: { language: Language }) {
  const t = createTranslator(language);
  const ru = resolveLanguage(language) === 'ru';
  const [location, setLocation] = useState<Location | null>(null);
  const [disks, setDisks] = useState<LocalDisk[]>([]);
  const [entries, setEntries] = useState<LocalDirectoryEntry[]>([]);
  const [selectedName, setSelectedName] = useState<string | null>(null);
  const [openedArchive, setOpenedArchive] = useState<LocalDirectoryEntry | null>(null);
  const [previewSession, setPreviewSession] = useState<{
    items: PreviewModalItem[];
    initialIndex: number;
    archiveSessionId?: string;
  } | null>(null);
  const [contextMenu, setContextMenu] = useState<{ entry: LocalDirectoryEntry; x: number; y: number } | null>(null);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(true);
  const [refresh, setRefresh] = useState(0);

  useEffect(() => {
    let current = true;
    setBusy(true);
    setEntries([]);
    setSelectedName(null);
    setError('');
    async function load() {
      if (location) {
        const rows = await api.listLocalFolder(location.disk.id, location.parts);
        rows.sort((a, b) => Number(b.directory) - Number(a.directory) || a.name.localeCompare(b.name));
        if (current) setEntries(rows);
      } else {
        const rows = await api.listLocalDisks();
        if (current) setDisks(rows);
      }
    }
    void load().catch((e) => { if (current) setError(errorMessage(e)); })
      .finally(() => { if (current) setBusy(false); });
    return () => { current = false; };
  }, [location, refresh]);

  const previewableEntries = buildPreviewQueue(
    entries,
    (entry) => entry.directory,
    (entry) => entry.name,
  );
  const selectedPreviewEntry =
    previewableEntries.find((entry) => entry.name === selectedName) ?? null;

  const openPreviewForEntry = useCallback(
    (entry: LocalDirectoryEntry) => {
      if (!location || entry.directory || !isPreviewableName(entry.name)) return;
      const modalItems: PreviewModalItem[] = previewableEntries.map((row) => ({
        id: row.name,
        name: row.name,
        sizeBytes: row.bytes,
        target: {
          kind: 'local',
          diskId: location.disk.id,
          parts: [...location.parts, row.name],
          name: row.name,
          sizeBytes: row.bytes,
        },
      }));
      const initialIndex = modalItems.findIndex((m) => m.id === entry.name);
      if (initialIndex < 0) return;
      setContextMenu(null);
      setPreviewSession({ items: modalItems, initialIndex });
    },
    [location, previewableEntries],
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
      if (previewSession || openedArchive) return;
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
      if (event.code === 'Space' && selectedPreviewEntry) {
        event.preventDefault();
        openPreviewForEntry(selectedPreviewEntry);
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [openPreviewForEntry, openedArchive, previewSession, selectedPreviewEntry]);

  const extractLocalArchiveSelection = (sessionId: string, ids: string[]) => {
    if (!openedArchive || !location) return;
    const archiveEntry = openedArchive;
    const sep = location.disk.mount.includes('\\') ? '\\' : '/';
    const baseMount = location.disk.mount.replace(/[\\/]+$/, '');
    const parentPath = location.parts.length
      ? `${baseMount}${sep}${location.parts.join(sep)}`
      : location.disk.mount;
    const archivePath = `${parentPath.replace(/[\\/]+$/, '')}${sep}${archiveEntry.name}`;
    void (async () => {
      try {
        const destination = await api.pickDownloadFolder(null);
        if (!destination) return;
        const conflicts = await api.archiveCheckConflicts(sessionId, ids, destination);
        let allowOverwrite = false;
        if (conflicts > 0) {
          allowOverwrite = await ask(
            ru
              ? `${conflicts} файлов уже существует в ${destination}. Заменить?`
              : `${conflicts} files already exist in ${destination}. Replace them?`,
            { kind: 'warning' },
          );
        }
        await api.archiveExtract({
          sessionId,
          selectedIds: ids,
          destinationDir: destination,
          allowOverwrite,
          accountId: 'local',
          remoteName: '',
          providerId: 'local',
          archivePath,
          archiveParentPath: parentPath,
        });
      } catch (e) {
        setError(errorMessage(e));
      }
    })();
  };

  const previewModal = previewSession ? (
    <CloudPreviewModal
      items={previewSession.items}
      initialIndex={previewSession.initialIndex}
      language={language}
      onClose={() => setPreviewSession(null)}
      onDownloadOriginal={
        previewSession.archiveSessionId
          ? (previewItem) => {
              extractLocalArchiveSelection(previewSession.archiveSessionId!, [previewItem.id]);
            }
          : undefined
      }
    />
  ) : null;

  const goUp = () => {
    if (!location || location.parts.length === 0) setLocation(null);
    else setLocation({ disk: location.disk, parts: location.parts.slice(0, -1) });
  };

  if (openedArchive && location) {
    const parentCrumbs = [
      { id: '__disks__', label: location.disk.label || location.disk.mount },
      ...location.parts.map((part, idx) => ({
        id: String(idx),
        label: part,
      })),
    ];
    return (
      <section className="bento-card panel">
        <ArchiveBrowserView
          target={{
            kind: 'local',
            diskId: location.disk.id,
            parts: [...location.parts, openedArchive.name],
            name: openedArchive.name,
            sizeBytes: openedArchive.bytes,
          }}
          archiveName={openedArchive.name}
          knownSize={openedArchive.bytes}
          language={language}
          parentBreadcrumbs={parentCrumbs}
          onSelectParentBreadcrumb={(crumb) => {
            setOpenedArchive(null);
            if (crumb.id === '__disks__') {
              setLocation({ disk: location.disk, parts: [] });
            } else {
              const count = Number(crumb.id) + 1;
              setLocation({ disk: location.disk, parts: location.parts.slice(0, count) });
            }
          }}
          onExitArchive={() => setOpenedArchive(null)}
          onDownloadEntireArchive={() => {
            void api.openLocalItem(location.disk.id, [...location.parts, openedArchive.name]);
          }}
          onExtractSelection={extractLocalArchiveSelection}
          onPreviewArchiveEntry={openPreviewForArchiveEntry}
          isPreviewActive={previewSession !== null}
        />
        {previewModal}
      </section>
    );
  }

  return (
    <section className="bento-card panel">
      <div className="toolbar">
        <h2>{t('localDisks')}</h2>
        {location && <button onClick={goUp}>{t('back')}</button>}
        {location && (
          <button
            disabled={!selectedPreviewEntry}
            title={t('preview')}
            aria-label={t('preview')}
            onClick={() => selectedPreviewEntry && openPreviewForEntry(selectedPreviewEntry)}
          >
            <Eye size={16} />
          </button>
        )}
        <button aria-label={t('refreshDisks')} title={t('refreshDisks')} onClick={() => setRefresh((v) => v + 1)}>
          <RefreshCw size={16}/>
        </button>
      </div>
      {location && <p className="selectable">{location.disk.mount}{location.parts.join('\\')}</p>}
      {error && <p role="alert" className="error-text">{error}</p>}
      {busy ? <p className="muted">{t('checking')}</p> : !error && (
        !location ? disks.length === 0 ? <p className="muted">{t('empty')}</p> : disks.map((disk) => (
          <button className="list-row" key={disk.id} onClick={() => setLocation({ disk, parts: [] })}>
            <HardDrive size={20}/><strong>{disk.label || disk.mount}</strong>
            {disk.label && <small>{disk.mount}</small>}
            {disk.availableBytes != null && <small>{t('availableDiskSpace', { size: formatBytes(disk.availableBytes) })}</small>}
            <ChevronRight size={16}/>
          </button>
        )) : entries.length === 0 ? <p className="muted">{t('empty')}</p> : entries.map((entry) => (
          <button
            className={`list-row${selectedName === entry.name ? ' row-focused' : ''}`}
            key={entry.name}
            onClick={() => setSelectedName(entry.name)}
            onDoubleClick={() => {
              const parts = [...location.parts, entry.name];
              if (entry.directory) setLocation({ disk: location.disk, parts });
              else if (isZipArchiveName(entry.name, entry.directory)) setOpenedArchive(entry);
              else if (isPreviewableName(entry.name)) openPreviewForEntry(entry);
              else void api.openLocalItem(location.disk.id, parts).catch((e) => setError(errorMessage(e)));
            }}
            onContextMenu={(e) => {
              e.preventDefault();
              setSelectedName(entry.name);
              setContextMenu({ entry, x: e.clientX, y: e.clientY });
            }}
          >
            {entry.directory ? (
              <Folder size={18}/>
            ) : isZipArchiveName(entry.name, entry.directory) ? (
              <Archive size={18}/>
            ) : (
              <File size={18}/>
            )}
            <strong>{entry.name}</strong>
            {entry.bytes != null && <small>{formatBytes(entry.bytes)}</small>}
            {entry.directory && <ChevronRight size={16}/>}
          </button>
        ))
      )}
      {contextMenu && location && (
        <div
          className="preview-context-menu"
          style={{ left: contextMenu.x, top: contextMenu.y }}
          role="menu"
          onClick={(e) => e.stopPropagation()}
        >
          {isZipArchiveName(contextMenu.entry.name, contextMenu.entry.directory) && (
            <button
              type="button"
              role="menuitem"
              onClick={() => {
                const entry = contextMenu.entry;
                setContextMenu(null);
                setOpenedArchive(entry);
              }}
            >
              <Archive size={14} /> {ru ? 'Открыть архив' : 'Open archive'}
            </button>
          )}
          {!contextMenu.entry.directory && isPreviewableName(contextMenu.entry.name) && (
            <button
              type="button"
              role="menuitem"
              onClick={() => openPreviewForEntry(contextMenu.entry)}
            >
              <Eye size={14} /> {t('preview')}
            </button>
          )}
          <button
            type="button"
            role="menuitem"
            onClick={() => {
              const entry = contextMenu.entry;
              setContextMenu(null);
              const parts = [...location.parts, entry.name];
              if (entry.directory) setLocation({ disk: location.disk, parts });
              else void api.openLocalItem(location.disk.id, parts).catch((e) => setError(errorMessage(e)));
            }}
          >
            {t('openItem')}
          </button>
        </div>
      )}
      {previewModal}
    </section>
  );
}
