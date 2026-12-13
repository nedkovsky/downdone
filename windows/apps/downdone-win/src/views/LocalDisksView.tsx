import { useEffect, useState } from 'react';
import { ChevronRight, File, Folder, HardDrive, RefreshCw } from 'lucide-react';
import { api } from '../api/tauri';
import { errorMessage } from '../components/RenameAccountModal';
import { createTranslator } from '../i18n/translations';
import type { Language, LocalDisk, LocalDirectoryEntry } from '../types/ipc';
import { formatBytes } from '../utils/format';

interface Location {
  disk: LocalDisk;
  parts: string[];
}

export function LocalDisksView({ language }: { language: Language }) {
  const t = createTranslator(language);
  const [location, setLocation] = useState<Location | null>(null);
  const [disks, setDisks] = useState<LocalDisk[]>([]);
  const [entries, setEntries] = useState<LocalDirectoryEntry[]>([]);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(true);
  const [refresh, setRefresh] = useState(0);

  useEffect(() => {
    let current = true;
    setBusy(true);
    setEntries([]);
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

  const goUp = () => {
    if (!location || location.parts.length === 0) setLocation(null);
    else setLocation({ disk: location.disk, parts: location.parts.slice(0, -1) });
  };
  return (
    <section className="bento-card panel">
      <div className="toolbar">
        <h2>{t('localDisks')}</h2>
        {location && <button onClick={goUp}>{t('back')}</button>}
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
          <button className="list-row" key={entry.name} onClick={() => {
            const parts = [...location.parts, entry.name];
            if (entry.directory) setLocation({ disk: location.disk, parts });
            else void api.openLocalItem(location.disk.id, parts).catch((e) => setError(errorMessage(e)));
          }}>
            {entry.directory ? <Folder size={18}/> : <File size={18}/>}
            <strong>{entry.name}</strong>
            {entry.bytes != null && <small>{formatBytes(entry.bytes)}</small>}
            {entry.directory && <ChevronRight size={16}/>}
          </button>
        ))
      )}
    </section>
  );
}
