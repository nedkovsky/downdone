import { useLayoutEffect, useMemo, useRef, useState } from 'react';
import {
  AlertCircle,
  ArrowDown,
  ArrowLeftRight,
  ArrowUpFromLine,
  Check,
  ChevronRight,
  Clock3,
  Cloud,
  Ellipsis,
  FileDown,
  Folder,
  Link2,
  Pause,
  Play,
  PlaySquare,
  Plus,
  RotateCw,
  Square,
  X,
} from 'lucide-react';
import { api } from '../api/tauri';
import { ProviderIcon } from '../components/ProviderIcon';
import { TorrentPrivacyIcons } from '../components/TorrentPrivacyIcons';
import { createTranslator, fileCountNoun } from '../i18n/translations';
import { formatBytes, formatEta, formatRelativeDate, formatSpeed } from '../utils/format';
import type { AccountDto, DownloadJobDto, Language, LanSnapshot } from '../types/ipc';
import type { P2pSessionSnapshot } from '../p2p/session';

export interface BentoHomeViewProps {
  lan: LanSnapshot | null;
  p2pSender: P2pSessionSnapshot | null;
  p2pReceiver: P2pSessionSnapshot | null;
  accounts: AccountDto[];
  jobs: DownloadJobDto[];
  language?: Language;
  mini?: boolean;
  isDragOver?: boolean;
  onNavigate: (route: string) => void;
  onOpenLink: () => void;
  onOpenTorrent: () => void;
  onRevealFile: (path: string) => void;
  onPause: (id: string) => void;
  onResume: (id: string) => void;
  onCancel: (id: string) => void;
  onStopSeeding: (id: string) => void;
  onPauseAll: () => void;
  onResumeAll: () => void;
  onRetry?: (id: string) => void;
}

function JobEngineIcon({ job, size = 15 }: { job: DownloadJobDto; size?: number }) {
  if (job.isSeeding) return <ArrowUpFromLine size={size} />;
  if (job.isUpload) return <ArrowUpFromLine size={size} />;
  switch (job.engineKind) {
    case 'torrent':
      return <FileDown size={size} />;
    case 'ytdlp':
      return <PlaySquare size={size} />;
    case 'p2pShare':
    case 'lanShare':
      return <ArrowLeftRight size={size} />;
    case 'rclone':
    case 'icloudDrive':
    case 'cloudPublic':
      return job.isDirectory ? <Folder size={size} /> : <Cloud size={size} />;
    default:
      return <ArrowDown size={size} />;
  }
}

/**
 * True two-row storage pill layout matching macOS BentoTwoRowStorageLayout (commit bed27e3):
 * measures available width and fits pills across at most 2 rows without scrolling,
 * reserving space for a dynamic localized "More" (…) pill when accounts overflow.
 */
function TwoRowStoragePills({
  accounts,
  language,
  onOpenStorage,
  onOpenAll,
}: {
  accounts: AccountDto[];
  language: Language;
  onOpenStorage: (accountId: string) => void;
  onOpenAll: () => void;
}) {
  const t = createTranslator(language);
  const containerRef = useRef<HTMLDivElement | null>(null);
  const [containerWidth, setContainerWidth] = useState(260);

  useLayoutEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    const update = () => {
      const w = el.clientWidth;
      if (w > 0) setContainerWidth(w);
    };
    update();
    if (typeof ResizeObserver !== 'undefined') {
      const ro = new ResizeObserver(update);
      ro.observe(el);
      return () => ro.disconnect();
    }
  }, []);

  const { visibleAccounts, hasOverflow } = useMemo(() => {
    const gap = 6;
    const moreLabel = t('more');
    const moreWidth = 34 + moreLabel.length * 7;
    const estimatePillWidth = (name: string) => {
      const clampedChars = Math.min(name.length, 18);
      return Math.min(186, 46 + clampedChars * 7.2);
    };

    const fitsInTwoRows = (items: AccountDto[], includeMore: boolean): boolean => {
      let row = 0;
      let x = 0;
      const widths = items.map((a) => estimatePillWidth(a.displayName));
      if (includeMore) widths.push(moreWidth);

      for (const w of widths) {
        const needed = x === 0 ? w : x + gap + w;
        if (needed <= containerWidth) {
          x = needed;
        } else if (row === 0) {
          row = 1;
          x = w;
        } else {
          return false;
        }
      }
      return true;
    };

    if (fitsInTwoRows(accounts, false)) {
      return { visibleAccounts: accounts, hasOverflow: false };
    }

    let count = accounts.length;
    while (count > 0 && !fitsInTwoRows(accounts.slice(0, count), true)) {
      count -= 1;
    }
    return { visibleAccounts: accounts.slice(0, count), hasOverflow: true };
  }, [accounts, containerWidth, t]);

  return (
    <div className="storage-pills-grid" ref={containerRef}>
      {visibleAccounts.map((a) => (
        <button
          className="pill"
          key={a.id}
          title={a.displayName}
          onClick={() => onOpenStorage(a.id)}
        >
          <ProviderIcon provider={a.provider} size={15} />
          <span
            className={`status-dot ${
              a.status === 'connected' ? 'green' : a.status === 'error' ? 'red' : 'orange'
            }`}
          />
          <span className="pill-label">{a.displayName}</span>
        </button>
      ))}
      {hasOverflow && (
        <button className="pill" onClick={onOpenAll} title={t('clouds')}>
          <Ellipsis size={14} />
          <span>{t('more')}</span>
        </button>
      )}
    </div>
  );
}

export function BentoHomeView({
  lan,
  p2pSender,
  p2pReceiver,
  accounts,
  jobs,
  language = 'system',
  mini = false,
  isDragOver = false,
  onNavigate,
  onOpenLink,
  onOpenTorrent,
  onRevealFile,
  onPause,
  onResume,
  onCancel,
  onStopSeeding,
  onPauseAll,
  onResumeAll,
  onRetry,
}: BentoHomeViewProps) {
  const t = createTranslator(language);
  const [showAllActive, setShowAllActive] = useState(false);

  const active = useMemo(
    () =>
      jobs.filter(
        (j) => ['queued', 'preparing', 'downloading', 'paused', 'waitingForDisk'].includes(j.status) || j.isSeeding,
      ),
    [jobs],
  );

  const completed = useMemo(
    () =>
      jobs
        .filter(
          (j) =>
            !j.isSeeding &&
            ['completed', 'finished', 'failed', 'cancelled', 'interrupted'].includes(j.status),
        )
        .sort((a, b) => (b.finishedAt ?? b.createdAt).localeCompare(a.finishedAt ?? a.createdAt)),
    [jobs],
  );

  const totalSpeed = active.reduce((n, j) => n + (j.speedBytesPerSec ?? 0), 0);
  const hasDownloading = active.some((j) =>
    ['queued', 'preparing', 'downloading'].includes(j.status),
  );
  const allPaused = active.length > 0 && active.every((j) => j.status === 'paused' && !j.isSeeding);
  const displayedActive = showAllActive ? active : active.slice(0, 10);
  const hiddenActiveCount = Math.max(0, active.length - displayedActive.length);

  const lanActiveTransfers =
    lan?.transfers.filter((tr) => !['completed', 'failed', 'cancelled'].includes(tr.status))
      .length ?? 0;
  const p2pSenderActive =
    p2pSender != null &&
    ['preparing', 'waiting', 'connecting', 'handshaking', 'transferring', 'verifying'].includes(
      p2pSender.status,
    );
  const p2pReceiverActive =
    p2pReceiver != null &&
    ['connecting', 'handshaking', 'transferring', 'verifying'].includes(p2pReceiver.status);
  const hasActiveShare = lanActiveTransfers > 0 || p2pSenderActive || p2pReceiverActive;
  const nearbyPeers = lan?.peers ?? [];

  const nearbyDevices = (limit: number) => {
    const visiblePeers = nearbyPeers.slice(0, limit);
    const more = nearbyPeers.length - visiblePeers.length;
    const description = nearbyPeers.map((peer) => peer.name).join(' · ');
    const empty = lan?.discoveryError ?? t('noNearbyDevices');
    return (
      <span className="home-share-peers" title={description || empty}>
        {visiblePeers.length > 0 && <span className="status-dot green" aria-hidden="true" />}
        <span className="home-share-peer-names">
          {visiblePeers.length === 0 ? (
            <span className="home-share-peer-name">{empty}</span>
          ) : (
            visiblePeers.map((peer) => (
              <span className="home-share-peer-name" key={peer.id}>{peer.name}</span>
            ))
          )}
        </span>
        {more > 0 && <span className="home-share-peer-extra">+{more}</span>}
      </span>
    );
  };

  const shareStatusText = () => {
    if (p2pSenderActive) {
      return `${t('shareInternetTab')} · ${p2pSender.fileCount} ${fileCountNoun(language, p2pSender.fileCount)}`;
    }
    if (p2pReceiverActive) {
      return `${t('shareInternetTab')} · ${t('transferActive')}`;
    }
    if (lanActiveTransfers > 0) {
      return `${lan?.receivingEnabled ? t('visibleOnLan') : t('notVisibleOnLan')} · ${t('transferActive')}`;
    }
    return lan?.receivingEnabled ? t('visibleOnLan') : t('notVisibleOnLan');
  };

  const shareCard = (
    <button type="button" className="bento-card action-tile share-card home-share-action"
      title={t('allShares')} onClick={() => onNavigate('/share')}>
      <span className={mini ? 'icon-chip sm' : 'icon-chip'}>
        <ArrowLeftRight size={mini ? 13 : 16} aria-hidden="true" />
      </span>
      <span className="action-tile-copy">
        <strong>{t('share')}</strong>
        {!mini && hasActiveShare && <small>{shareStatusText()}</small>}
        {nearbyDevices(mini ? 1 : 2)}
      </span>
      {hasActiveShare && <span className="status-dot red home-share-activity" aria-hidden="true" />}
    </button>
  );

  const formatJobSizeText = (j: DownloadJobDto): string => {
    if (j.isSeeding) {
      const up = j.uploadSpeedBytesPerSec ? formatSpeed(j.uploadSpeedBytesPerSec) : null;
      return [t('seeding'), up, j.shareRatio != null ? `${t('ratio')} ${j.shareRatio.toFixed(2)}` : null]
        .filter(Boolean)
        .join(' · ');
    }
    if (j.downloadedBytes > 0 && j.totalBytes) {
      return `${formatBytes(j.downloadedBytes)} / ${formatBytes(j.totalBytes)}`;
    }
    if (j.totalBytes) return formatBytes(j.totalBytes);
    if (j.downloadedBytes > 0) return formatBytes(j.downloadedBytes);
    return j.providerLabel || j.accountDisplayName || '';
  };

  const formatJobRightText = (j: DownloadJobDto): string => {
    if (j.isSeeding) {
      return j.torrentPeers != null ? `${t('peers')}: ${j.torrentPeers}` : t('seeding');
    }
    if (j.status === 'waitingForDisk') return [t('waitingForDisk'), j.destinationVolumeLabel].filter(Boolean).join(' · ');
    if (j.status === 'paused') return j.isUpload ? t('statusUploadPaused') : t('paused');
    if (j.status === 'queued') return j.isUpload ? t('statusUploadQueued') : t('queued');
    if (j.status === 'preparing')
      return j.isUpload ? t('statusUploadPreparing') : t('preparing');
    const parts: string[] = [];
    if (j.speedBytesPerSec && j.speedBytesPerSec > 0) parts.push(formatSpeed(j.speedBytesPerSec));
    if (j.etaSeconds != null && j.etaSeconds > 0) parts.push(formatEta(j.etaSeconds));
    return parts.length > 0
      ? parts.join(' · ')
      : j.isUpload
        ? t('statusUploading')
        : t('downloading');
  };

  const activeCard = (
    <section className="bento-card active-card">
      <div className="card-heading">
        <button className="heading-link" onClick={() => onNavigate('/active')}>
          <span>{t('active')}</span>
          {active.length > 0 && <span className="count">{active.length}</span>}
        </button>

        {totalSpeed > 0 ? (
          <span className="live-status">
            <span className="status-dot green" />
            {formatSpeed(totalSpeed)}
          </span>
        ) : hasDownloading ? (
          <span className="live-status">
            <span className="status-dot green" />
            {active.some((j) => j.isUpload && j.status === 'downloading')
              ? t('statusUploading')
              : t('downloading')}
          </span>
        ) : allPaused ? (
          <span className="live-status">
            <span className="status-dot orange" />
            {t('paused')}
          </span>
        ) : null}
      </div>

      <div className="card-content">
        {!active.length ? (
          <div className="empty-state">{t('empty')}</div>
        ) : (
          <div className="job-list">
            {displayedActive.map((job) => {
              const percent = job.isSeeding
                ? 100
                : job.totalBytes && job.totalBytes > 0
                  ? Math.min(100, Math.max(0, (job.downloadedBytes / job.totalBytes) * 100))
                  : null;
              return (
                <div className="active-row" key={job.id}>
                  {!mini && (
                    <span className={`icon-chip ${job.isSeeding ? 'seeding' : ''}`}>
                      <JobEngineIcon job={job} />
                    </span>
                  )}

                  <div className="job-main">
                    <div className="job-title">
                      <div className="job-name" title={job.name}>
                        {job.name}
                      </div>
                      {job.torrentPrivacy && <TorrentPrivacyIcons privacy={job.torrentPrivacy} language={language} />}
                    </div>
                    <div className="job-sub">
                      <span className={job.isSeeding ? 'seeding-text' : ''}>
                        {formatJobSizeText(job)}
                      </span>
                      <span className={job.isSeeding ? 'seeding-text' : ''}>
                        {formatJobRightText(job)}
                      </span>
                    </div>
                    <progress
                      className={job.isSeeding ? 'seeding' : job.status === 'paused' ? 'paused' : ''}
                      max="100"
                      value={percent ?? undefined}
                      aria-label={job.name}
                    />
                  </div>

                  {!job.isSeeding && percent != null && (
                    <span className="job-pct">{Math.round(percent)}%</span>
                  )}

                  <div className="row-actions">
                    {job.canStopSeeding ? (
                      <button
                        className={`round-button ${mini ? 'sm' : ''}`}
                        aria-label={t('stopSeeding')}
                        title={t('stopSeeding')}
                        onClick={() => onStopSeeding(job.id)}
                      >
                        <Square size={mini ? 10 : 12} />
                      </button>
                    ) : (
                      <>
                        {job.canPause && (
                          <button
                            className={`round-button ${mini ? 'sm' : ''}`}
                            aria-label={t('pause')}
                            title={t('pause')}
                            onClick={() => onPause(job.id)}
                          >
                            <Pause size={mini ? 11 : 13} />
                          </button>
                        )}
                        {job.canResume && (
                          <button
                            className={`round-button ${mini ? 'sm' : ''}`}
                            aria-label={t('resume')}
                            title={t('resume')}
                            onClick={() => onResume(job.id)}
                          >
                            <Play size={mini ? 11 : 13} />
                          </button>
                        )}
                        {job.canCancel && (
                          <button
                            className={`round-button ${mini ? 'sm' : ''}`}
                            aria-label={t('cancel')}
                            title={t('cancel')}
                            onClick={() => onCancel(job.id)}
                          >
                            <X size={mini ? 11 : 13} />
                          </button>
                        )}
                      </>
                    )}
                  </div>
                </div>
              );
            })}

            {hiddenActiveCount > 0 && (
              <div style={{ paddingTop: 10, paddingBottom: 4 }}>
                <button className="pill" onClick={() => setShowAllActive(true)}>
                  {hiddenActiveCount} {t('moreLower')}
                </button>
              </div>
            )}
          </div>
        )}
      </div>

      {/* Footer hidden when active list is empty (matches macOS bed27e3) */}
      {active.length > 0 && (
        <footer className="card-footer">
          <span>
            {active.length} {active.length === 1 ? t('downloadOne') : t('downloads')}
          </span>
          <button className="text-button" onClick={allPaused ? onResumeAll : onPauseAll}>
            {allPaused ? t('resumeAll') : t('pauseAll')}
          </button>
        </footer>
      )}
    </section>
  );

  // Compact Mini Mode layout (matching macOS bed27e3)
  if (mini) {
    return (
      <main className="bento-mini">
        <div className="mini-tiles">
          <button className="bento-card action-tile" onClick={onOpenLink}>
            <span className="icon-chip sm">
              <Link2 size={13} />
            </span>
            <strong>{t('download')}</strong>
          </button>
          <button
            className={`bento-card action-tile ${isDragOver ? 'drop-target' : ''}`}
            onClick={onOpenTorrent}
          >
            <span className="icon-chip sm">
              <FileDown size={13} />
            </span>
            <strong>{t('p2p')}</strong>
          </button>
        </div>

        {activeCard}

        {/* Collapsed 44px Completed bar */}
        <button className="mini-link-tile" onClick={() => onNavigate('/completed')}>
          <strong>{t('completed')}</strong>
          {completed.length > 0 && <span className="mini-badge">{completed.length}</span>}
          <ChevronRight size={14} className="mini-chevron" />
        </button>

        {/* Collapsed 44px Storages bar */}
        <div className="mini-bar">
          <div className="mini-storages-row">
            {accounts.length === 0 ? (
              <button className="pill compact" onClick={() => onNavigate('/add-storage')}>
                <Plus size={12} />
                <span>{t('connectStorage')}</span>
              </button>
            ) : (
              accounts.slice(0, 4).map((a) => (
                <button
                  className="pill compact"
                  key={a.id}
                  onClick={() => onNavigate(`/storage/${encodeURIComponent(a.id)}`)}
                >
                  <ProviderIcon provider={a.provider} size={13} />
                  <span
                    className={`status-dot ${
                      a.status === 'connected' ? 'green' : a.status === 'error' ? 'red' : 'orange'
                    }`}
                  />
                  <span className="pill-label">{a.displayName}</span>
                </button>
              ))
            )}
          </div>
          <button
            className="round-button sm"
            aria-label={t('clouds')}
            title={t('clouds')}
            onClick={() => onNavigate('/storages')}
          >
            <ChevronRight size={13} />
          </button>
        </div>

        {shareCard}
      </main>
    );
  }

  // Normal 3-column Bento v5 layout
  return (
    <main className="bento-home">
      <div className="home-left">
        <div className="home-tiles">
          <button className="bento-card action-tile" onClick={onOpenLink}>
            <span className="icon-chip">
              <Link2 size={16} />
            </span>
            <span className="action-tile-copy">
              <strong>{t('download')}</strong>
              <small>{t('anyLinks')}</small>
            </span>
          </button>

          <button
            className={`bento-card action-tile ${isDragOver ? 'drop-target' : ''}`}
            onClick={onOpenTorrent}
          >
            <span className="icon-chip">
              <FileDown size={16} />
            </span>
            <span className="action-tile-copy">
              <strong>{t('p2p')}</strong>
              <small>{t('torrent')}</small>
            </span>
          </button>
        </div>

        {activeCard}
      </div>

      <div className="home-right">
        <section className="bento-card storages-card">
          <button
            className="card-heading heading-link"
            onClick={() => onNavigate('/storages')}
            title={t('clouds')}
          >
            <span>{t('clouds')}</span>
            {accounts.length > 0 && <span className="count">{accounts.length}</span>}
            <span className="drill-icon">
              <ChevronRight size={13} />
            </span>
          </button>

          {accounts.length === 0 ? (
            <div>
              <button className="pill" onClick={() => onNavigate('/add-storage')}>
                <Plus size={14} />
                <span>{t('connectStorage')}</span>
              </button>
            </div>
          ) : (
            <TwoRowStoragePills
              accounts={accounts}
              language={language}
              onOpenStorage={(id) => onNavigate(`/storage/${encodeURIComponent(id)}`)}
              onOpenAll={() => onNavigate('/storages')}
            />
          )}
        </section>

        {shareCard}

        {/* Completed Card: count badge, empty state, click-to-reveal */}
        <section className="bento-card completed-card">
          <button
            className="card-heading heading-link"
            onClick={() => onNavigate('/completed')}
            title={t('completed')}
          >
            <span>{t('completed')}</span>
            {completed.length > 0 && <span className="count">{completed.length}</span>}
            <span className="drill-icon">
              <ChevronRight size={13} />
            </span>
          </button>

          {completed.length === 0 ? (
            <div className="empty-subtle">{t('noCompletedYet')}</div>
          ) : (
            <div className="completed-list">
              {completed.slice(0, 20).map((job) => {
                const isDone = job.status === 'completed' || job.status === 'finished';
                const canReveal = isDone && !job.isUpload && job.destinationExists;
                return (
                  <div className="completed-row" key={job.id}>
                    <button
                      type="button"
                      className="completed-row"
                      style={{
                        borderTop: 0,
                        padding: 0,
                        flex: 1,
                        minWidth: 0,
                        background: 'transparent',
                      }}
                      title={canReveal ? t('revealInExplorer') : job.errorMessage || job.name}
                      onClick={() => {
                        if (canReveal) {
                          onRevealFile(job.destinationPath);
                        } else {
                          onNavigate('/completed');
                        }
                      }}
                    >
                      {job.status === 'failed' ? (
                        <AlertCircle size={16} className="error-text" />
                      ) : job.status === 'cancelled' || job.status === 'interrupted' ? (
                        <Clock3 size={16} className="warning-text" />
                      ) : (
                        <Check size={16} />
                      )}
                      <span>
                        <strong title={job.name}>{job.name}</strong>
                        <small>
                          {[
                            isDone && job.isUpload
                              ? t('statusUploaded')
                              : formatBytes(job.totalBytes ?? (job.downloadedBytes > 0 ? job.downloadedBytes : null)),
                            isDone
                              ? formatRelativeDate(job.finishedAt ?? job.createdAt, language)
                              : job.isUpload && job.status === 'failed'
                                ? t('statusUploadFailed')
                                : job.isUpload && job.status === 'cancelled'
                                  ? t('statusUploadCancelled')
                                  : job.isUpload && job.status === 'interrupted'
                                    ? t('statusUploadInterrupted')
                                    : job.status === 'failed'
                                      ? t('statusFailed')
                                      : job.status === 'cancelled'
                                        ? t('statusCancelled')
                                        : t('statusInterrupted'),
                          ]
                            .filter(Boolean)
                            .join(' · ')}
                        </small>
                      </span>
                    </button>
                    {!isDone && job.canRetry && (
                      <button
                        type="button"
                        className="round-button sm"
                        aria-label={t('retry')}
                        title={t('retry')}
                        onClick={() => {
                          if (onRetry) {
                            onRetry(job.id);
                          } else {
                            void api.retryDownload(job.id).catch(() => {});
                          }
                        }}
                      >
                        <RotateCw size={12} />
                      </button>
                    )}
                  </div>
                );
              })}
            </div>
          )}
        </section>
      </div>
    </main>
  );
}
