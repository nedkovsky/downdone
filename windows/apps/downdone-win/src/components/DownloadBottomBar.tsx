import type { DownloadJobDto, Language } from '../types/ipc';
import { createTranslator } from '../i18n/translations';
import { formatSpeed } from '../utils/format';
export interface DownloadBottomBarProps { jobs: DownloadJobDto[]; language?: Language; onOpen: () => void }
export function DownloadBottomBar({ jobs, language = 'system', onOpen }: DownloadBottomBarProps) {
  const active = jobs.filter(j => ['queued', 'preparing', 'downloading', 'paused', 'waitingForDisk'].includes(j.status));
  if (!active.length) return null;
  const t = createTranslator(language);
  const waiting = active.every(job => job.status === 'waitingForDisk');
  const allPaused = active.every(job => job.status === 'paused');
  const uploads = active.filter(job => job.isUpload).length;
  const label = uploads === 0 ? t('downloads') : uploads === active.length ? t('uploads') : t('active');
  const speed = active.reduce((sum, job) => sum + (job.speedBytesPerSec ?? 0), 0);
  return <button className="download-bottom-bar" onClick={onOpen}><span className={`status-dot ${allPaused || waiting ? 'orange' : 'green'}`}/><span>{active.length} {label}</span><span>{waiting ? t('waitingForDisk') : allPaused ? t('paused') : formatSpeed(speed)}</span></button>;
}
