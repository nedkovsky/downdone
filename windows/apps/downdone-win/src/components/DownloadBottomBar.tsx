import type { DownloadJobDto, Language } from '../types/ipc';
import { createTranslator } from '../i18n/translations';
import { formatSpeed } from '../utils/format';
export interface DownloadBottomBarProps { jobs: DownloadJobDto[]; language?: Language; onOpen: () => void }
export function DownloadBottomBar({ jobs, language = 'system', onOpen }: DownloadBottomBarProps) { const active = jobs.filter(j => ['queued', 'preparing', 'downloading', 'paused'].includes(j.status)); if (!active.length) return null; const t = createTranslator(language); const allPaused = active.every(job => job.status === 'paused'); const speed = active.reduce((sum, job) => sum + (job.speedBytesPerSec ?? 0), 0); return <button className="download-bottom-bar" onClick={onOpen}><span className={`status-dot ${allPaused ? 'orange' : 'green'}`}/><span>{active.length} {t('downloads')}</span><span>{allPaused ? t('paused') : formatSpeed(speed)}</span></button>; }
