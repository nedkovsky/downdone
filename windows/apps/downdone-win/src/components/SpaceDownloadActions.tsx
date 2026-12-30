import { useState, useSyncExternalStore } from 'react';
import type { DownloadAPI } from '../../../../../Server/signaling/public/assets/space-transfer.js';
import type { createTranslator } from '../i18n/translations';
import { getSpaceJobs, startSpaceDownload, subscribeSpaceJobs } from '../p2p/spaceDownloads';
import { formatBytes, formatSpeed } from '../utils/format';

type Picker = (options: { suggestedName: string }) => Promise<FileSystemFileHandle>;
type Props = {
  queue: DownloadAPI;
  itemId: string;
  size: number;
  name: string;
  available: boolean;
  t: ReturnType<typeof createTranslator>;
};
export function SpaceDownloadActions({ queue, itemId, size, name, available, t }: Props) {
  useSyncExternalStore(subscribeSpaceJobs, getSpaceJobs);
  const [failed, setFailed] = useState(false);
  const [choosing, setChoosing] = useState(false);
  const task = queue.fileDownloads().filter(row => row.itemId === itemId).at(-1);
  const active = task && ['connecting', 'receiving', 'paused'].includes(task.state);
  async function start() {
    setFailed(false);
    setChoosing(true);
    try {
      const safeName = name.replace(/[\\/:*?"<>|\x00-\x1f]/g, '_') || 'download';
      const picker = (window as Window & {showSaveFilePicker?: Picker}).showSaveFilePicker;
      const handle = picker && await picker.call(window, { suggestedName: safeName });
      const writer = handle && (await handle.createWritable()).getWriter();
      setFailed(!await startSpaceDownload(queue, itemId, handle?.name ?? safeName, size, writer));
    } catch (e) {
      setFailed(!(e instanceof DOMException && e.name === 'AbortError'));
    } finally { setChoosing(false); }
  }
  return <span className="share-row-actions" onPointerDown={e => e.stopPropagation()}>
    {task && <small>{formatBytes(task.bytes)} / {formatBytes(task.total)}
      {task.speed > 0 && ' · ' + formatSpeed(task.speed)}
      {task.state === 'completed' && ' · ' + t('statusCompleted')}
    </small>}
    {(failed || task?.state === 'failed') && <small role="alert">{t('statusFailed')}</small>}
    {active ? <>
      {task.state === 'paused'
        ? <button type="button" disabled={!available} onClick={() => void queue.resumeDownload(task.id)}>{t('resume')}</button>
        : <button type="button" onClick={() => queue.pauseDownload(task.id)}>{t('pause')}</button>}
      <button type="button" onClick={() => queue.cancelDownload(task.id)}>{t('cancel')}</button>
    </> : <button type="button" disabled={!available || choosing} onClick={() => void start()}>{t('download')}</button>}
  </span>;
}
