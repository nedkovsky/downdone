import { useEffect, useState } from 'react';
import { api } from '../api/tauri';
import { ReplaceLinkModal } from '../components/ReplaceLinkModal';
import { P2pConnectivityHintBanner } from '../components/P2pConnectivityHintBanner';
import { TorrentPrivacyIcons } from '../components/TorrentPrivacyIcons';
import { createTranslator } from '../i18n/translations';
import { formatBytes, formatEta, formatSpeed } from '../utils/format';
import type { DownloadJobDto, Language, P2pConnectivitySettings } from '../types/ipc';

const isActiveJob = (j: DownloadJobDto) =>
  ['queued', 'preparing', 'downloading', 'paused', 'waitingForDisk'].includes(j.status) || j.isSeeding;

export function DownloadsView({
  jobs,
  mode,
  language,
  p2pConnectivity,
  onEnableP2pMethods,
  onOpenP2pSettings,
  run,
  confirmHistory,
  onSettings,
  openSourceFolder,
}: {
  jobs: DownloadJobDto[];
  mode: 'active' | 'completed';
  language: Language;
  p2pConnectivity: P2pConnectivitySettings;
  onEnableP2pMethods: (mode: 'p2p' | 'torrent') => Promise<void>;
  onOpenP2pSettings: () => void;
  run: (action: () => Promise<unknown>) => void;
  confirmHistory: () => void;
  onSettings: () => void;
  openSourceFolder: (accountId: string, path: string) => void;
}) {
  const t = createTranslator(language);
  const [filter, setFilter] = useState<'all' | 'active' | 'completed' | 'attention'>(mode);
  const [replaceJob, setReplaceJob] = useState<DownloadJobDto | null>(null);
  useEffect(() => setFilter(mode), [mode]);

  const statusLabel = (j: DownloadJobDto): string => {
    if (j.isSeeding) return t('seeding');
    if (j.isUpload) {
      switch (j.status) {
        case 'queued':
          return t('statusUploadQueued');
        case 'preparing':
          return t('statusUploadPreparing');
        case 'downloading':
          return t('statusUploading');
        case 'paused':
          return t('statusUploadPaused');
        case 'completed':
        case 'finished':
          return t('statusUploaded');
        case 'failed':
          return t('statusUploadFailed');
        case 'cancelled':
          return t('statusUploadCancelled');
        case 'interrupted':
          return t('statusUploadInterrupted');
      }
    }
    switch (j.status) {
      case 'waitingForDisk':
        return [t('waitingForDisk'), j.destinationVolumeLabel].filter(Boolean).join(' · ');
      case 'queued':
        return t('statusQueued');
      case 'preparing':
        return t('statusPreparing');
      case 'downloading':
        return t('statusDownloading');
      case 'paused':
        return t('statusPaused');
      case 'completed':
      case 'finished':
        return t('statusCompleted');
      case 'failed':
        return t('statusFailed');
      case 'cancelled':
        return t('statusCancelled');
      case 'interrupted':
        return t('statusInterrupted');
      default:
        return j.status;
    }
  };

  const visible = jobs.filter((j) => {
    if (filter === 'all') return true;
    if (filter === 'active') return isActiveJob(j);
    if (filter === 'attention') return ['failed', 'interrupted'].includes(j.status);
    return !isActiveJob(j) && !['failed', 'interrupted'].includes(j.status);
  });

  return (
    <main className="page">
      <section className="bento-card panel">
        <div className="toolbar">
          <h2>{mode === 'active' ? t('active') : t('completed')}</h2>
          {(['all', 'active', 'completed', 'attention'] as const).map((f) => (
            <button
              className={filter === f ? 'selected' : ''}
              key={f}
              onClick={() => setFilter(f)}
            >
              {
                {
                  all: t('all'),
                  active: t('active'),
                  completed: t('completed'),
                  attention: t('attention'),
                }[f]
              }
            </button>
          ))}
        </div>

        <div className="toolbar">
          <button onClick={() => run(api.pauseAllDownloads)}>{t('pauseAll')}</button>
          <button onClick={() => run(api.resumeAllDownloads)}>{t('resumeAll')}</button>
          <button onClick={() => run(api.cancelAllDownloads)}>{t('cancelAll')}</button>
          <button onClick={() => run(api.clearAttentionDownloads)}>{t('clearAttention')}</button>
          <button onClick={confirmHistory}>{t('clearHistory')}</button>
        </div>

        {!visible.length && <p className="muted">{t('empty')}</p>}

        {visible.map((j) => {
          const pct = j.isSeeding
            ? 100
            : j.totalBytes && j.totalBytes > 0
              ? Math.max(0, Math.min(100, (j.downloadedBytes / j.totalBytes) * 100))
              : 0;
          const providerText = j.providerLabel || j.accountDisplayName;
          const source = j.source;

          return (
            <article className="download-detail" key={j.id}>
              <div className="toolbar">
                <strong>{j.name}</strong>
                {providerText && <span className="badge">{providerText}</span>}
                <span className="badge">{j.engineKind}</span>
                {j.torrentPrivacy && <TorrentPrivacyIcons privacy={j.torrentPrivacy} language={language} />}
                <span className={`badge ${j.isSeeding ? 'green-badge' : ''}`}>
                  {statusLabel(j)}
                </span>
              </div>

              <small className="path">{j.destinationPath}</small>

              <progress
                className={j.isSeeding ? 'seeding' : j.status === 'paused' ? 'paused' : ''}
                max={100}
                value={pct}
              />

              <div className="toolbar metrics">
                <span>
                  {formatBytes(j.downloadedBytes)} / {formatBytes(j.totalBytes)}
                </span>
                <span>{Math.round(pct)}%</span>
                {j.archiveTotalFiles != null && j.archiveTotalFiles > 0 && (
                  <span>
                    {(j.archiveExtractedFiles ?? 0)} / {j.archiveTotalFiles} {t('archiveFilesUnit')}
                    {j.archiveUncompressedTotal != null &&
                      ` (${formatBytes(j.archiveUncompressedWritten ?? 0)} / ${formatBytes(j.archiveUncompressedTotal)})`}
                  </span>
                )}
                {j.archiveCurrentEntry && isActiveJob(j) && (
                  <small className="muted">{j.archiveCurrentEntry}</small>
                )}
                {j.speedBytesPerSec != null && <span>{formatSpeed(j.speedBytesPerSec)}</span>}
                {!j.isSeeding && j.etaSeconds != null && <span>ETA {formatEta(j.etaSeconds)}</span>}
                {j.torrentSeeders != null && (
                  <span>
                    {t('seeders')}: {j.torrentSeeders}
                  </span>
                )}
                {j.torrentPeers != null && (
                  <span>
                    {t('peers')}: {j.torrentPeers}
                  </span>
                )}
                {j.uploadSpeedBytesPerSec != null && j.uploadSpeedBytesPerSec > 0 && (
                  <span>
                    {t('upload')}: {formatSpeed(j.uploadSpeedBytesPerSec)}
                  </span>
                )}
                {j.shareRatio != null && (
                  <span>
                    {t('ratio')}: {j.shareRatio.toFixed(2)}
                  </span>
                )}
              </div>

              {j.archiveEntryPaths && j.archiveEntryPaths.length > 0 && (
                <details className="archive-job-files">
                  <summary>
                    {t('selectedFilesCount', {
                      count: j.archiveTotalFiles ?? j.archiveEntryPaths.length,
                    })}
                  </summary>
                  <ul>
                    {j.archiveEntryPaths.slice(0, 50).map((entryPath, idx) => (
                      <li key={idx}>
                        <small className="path">{entryPath}</small>
                      </li>
                    ))}
                    {(j.archiveTotalFiles ?? j.archiveEntryPaths.length) > 50 && (
                      <li>
                        <small className="muted">
                          {t('andMoreItems', {
                            count: (j.archiveTotalFiles ?? j.archiveEntryPaths.length) - 50,
                          })}
                        </small>
                      </li>
                    )}
                  </ul>
                </details>
              )}

              {j.errorMessage && <p className="error-text selectable">{j.errorMessage}</p>}

              {j.engineKind === 'torrent' && j.status === 'failed' && (
                <P2pConnectivityHintBanner
                  mode="torrent"
                  language={language}
                  connectivity={p2pConnectivity}
                  onEnableMethods={onEnableP2pMethods}
                  onOpenSettings={onOpenP2pSettings}
                />
              )}

              <div className="toolbar">
                {j.canStopSeeding && (
                  <button className="primary" onClick={() => run(() => api.stopSeeding(j.id))}>
                    {t('stopSeeding')}
                  </button>
                )}
                {j.canPause && !j.isSeeding && !j.isUpload && (
                  <button onClick={() => run(() => api.pauseDownload(j.id))}>{t('pause')}</button>
                )}
                {j.canResume && !j.isUpload && (
                  <button onClick={() => run(() => api.resumeDownload(j.id))}>{t('resume')}</button>
                )}
                {j.canReplaceLink && (
                  <button onClick={() => setReplaceJob(j)}>{t('replaceLink')}</button>
                )}
                {j.canCancel && !j.isSeeding && (
                  <button onClick={() => run(() => api.cancelDownload(j.id))}>{t('cancel')}</button>
                )}
                {j.canRetry && (
                  <button onClick={() => run(() => api.retryDownload(j.id))}>
                    {j.isUpload ? t('retryUpload') : t('retry')}
                  </button>
                )}
                {j.canRedownload && !j.isUpload && (
                  <button onClick={() => run(() => api.redownload(j.id))}>
                    {t('redownload')}
                  </button>
                )}
                {j.uploadNeedsReconnect && (
                  <button className="primary" onClick={onSettings}>
                    {t('reconnect')}
                  </button>
                )}
                {source && mode === 'completed' && (
                  <button onClick={() => {
                    if (source.kind === 'website') {
                      run(() => api.openUrl(source.url));
                    } else {
                      openSourceFolder(j.accountId, source.path);
                    }
                  }}>
                    {t('openDownloadSource')}
                  </button>
                )}
                {!j.isUpload && j.destinationExists && (
                  <button onClick={() => run(() => api.revealInExplorer(j.destinationPath))}>
                    {t('revealInExplorer')}
                  </button>
                )}
                {!isActiveJob(j) && (
                  <button
                    aria-label={t('removeFromHistory')}
                    title={t('removeFromHistory')}
                    onClick={() => run(() => api.removeDownload(j.id))}
                  >
                    {t('remove')}
                  </button>
                )}
              </div>
            </article>
          );
        })}
      </section>
      {replaceJob && (
        <ReplaceLinkModal
          job={replaceJob}
          language={language}
          onClose={() => setReplaceJob(null)}
        />
      )}
    </main>
  );
}
