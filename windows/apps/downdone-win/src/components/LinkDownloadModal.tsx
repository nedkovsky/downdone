import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ExternalLink, FileDown, Folder, FolderOpen, Globe, Image as ImageIcon, Link2, Magnet, Radio, ShieldCheck, X } from 'lucide-react';
import { open } from '@tauri-apps/plugin-dialog';
import { api } from '../api/tauri';
import { createTranslator } from '../i18n/translations';
import { errorMessage } from './RenameAccountModal';
import { formatBytes, formatEta } from '../utils/format';
import { isComponentUsable } from '../types/ipc';
import type {
  AppSettings,
  ComponentDownloadProgressDto,
  ComponentStatusDto,
  MediaAudioFormat,
  MediaDownloadMode,
  MediaExportOptions,
  MediaVideoContainer,
  ResolvedAnyLinkDto,
} from '../types/ipc';

export interface LinkDownloadModalProps {
  settings: AppSettings;
  components: ComponentStatusDto[];
  componentProgress: Record<string, ComponentDownloadProgressDto>;
  componentDownloading: boolean;
  downloadComponents: (action: () => Promise<unknown>) => Promise<void>;
  initialUrl?: string | null;
  onClose: () => void;
  onEnqueued: (message?: string) => void;
  onOpenMagnet: (magnetUri: string) => void;
  onOpenTorrentFile?: (torrentPath: string) => void;
  onStartP2pReceive: (
    link: { sessionId: string; secret: string; signalingOrigin: string },
    destinationDir: string,
  ) => void;
}

const DEFAULT_MEDIA_OPTIONS: MediaExportOptions = {
  mode: 'video',
  qualityId: 'max',
  videoContainer: 'auto',
  audioFormat: 'original',
  mp3BitrateKbps: 192,
  wavSampleRate: 48000,
  wavChannels: 2,
  audioLanguage: null,
  includeSubtitles: false,
  subtitleLanguage: null,
  includeThumbnail: false,
  liveDurationSeconds: 1800,
};

export function LinkDownloadModal({
  settings,
  components,
  componentProgress,
  componentDownloading,
  downloadComponents,
  initialUrl = null,
  onClose,
  onEnqueued,
  onOpenMagnet,
  onOpenTorrentFile,
  onStartP2pReceive,
}: LinkDownloadModalProps) {
  const t = createTranslator(settings.language);
  const [urlInput, setUrlInput] = useState(initialUrl ?? '');
  const [resolving, setResolving] = useState(false);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState('');
  const [resolved, setResolved] = useState<ResolvedAnyLinkDto | null>(null);
  const [destinationDir, setDestinationDir] = useState<string>(settings.defaultDownloadDir ?? '');

  // Media options state
  const [mediaOpts, setMediaOpts] = useState<MediaExportOptions>(DEFAULT_MEDIA_OPTIONS);
  const [selectedPlaylistIds, setSelectedPlaylistIds] = useState<Set<string>>(new Set());
  const [selectedPhotoIds, setSelectedPhotoIds] = useState<Set<string>>(new Set());

  const reqSeqRef = useRef(0);
  const inputRef = useRef<HTMLInputElement | null>(null);

  const resolveLink = useCallback(async (raw: string) => {
    const trimmed = raw.trim();
    const mySeq = ++reqSeqRef.current;
    if (!trimmed) {
      setResolved(null);
      setError('');
      setResolving(false);
      return;
    }
    setResolving(true);
    setError('');
    setResolved(null);
    try {
      const result = await api.resolveAnyLink(trimmed);
      if (reqSeqRef.current !== mySeq) return;
      setResolved(result);
      if (result.kind === 'media') {
        const meta = result.metadata;
        const firstQuality = meta.videoQualities[0]?.id ?? 'max';
        const firstContainer = meta.availableContainers[0] ?? 'auto';
        setMediaOpts({
          ...DEFAULT_MEDIA_OPTIONS,
          qualityId: firstQuality,
          videoContainer: firstContainer,
          audioLanguage: meta.audioLanguages[0]?.code ?? null,
          subtitleLanguage: meta.subtitleLanguages?.[0] ?? null,
          liveDurationSeconds: meta.isLive ? 1800 : null,
        });
        setSelectedPlaylistIds(new Set(meta.playlistItems.map((it) => it.id)));
        setSelectedPhotoIds(new Set((meta.photoItems ?? []).map((it) => it.id)));
      }
    } catch (err) {
      if (reqSeqRef.current !== mySeq) return;
      setError(errorMessage(err));
    } finally {
      if (reqSeqRef.current === mySeq) {
        setResolving(false);
      }
    }
  }, []);

  // Auto-resolve initialUrl or auto-read clipboard on mount
  useEffect(() => {
    let active = true;
    void (async () => {
      if (initialUrl && initialUrl.trim()) {
        const trimmed = initialUrl.trim();
        setUrlInput(trimmed);
        await resolveLink(trimmed);
        return;
      }
      try {
        if (navigator.clipboard && typeof navigator.clipboard.readText === 'function') {
          const clipText = await navigator.clipboard.readText();
          if (!active || !clipText?.trim()) return;
          const extracted = await api.extractClipboardLink(clipText);
          if (!active || !extracted) return;
          setUrlInput(extracted);
          await resolveLink(extracted);
        }
      } catch {
        // Silently open empty input with autofocus
      }
    })();
    return () => {
      active = false;
      reqSeqRef.current += 1;
    };
  }, [initialUrl, resolveLink]);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [onClose]);

  const handleUrlChange = (value: string) => {
    setUrlInput(value);
    reqSeqRef.current += 1; // invalidate any in-flight resolve
    setResolving(false);
    setError('');
    setResolved(null);
  };

  const pickDestination = async () => {
    try {
      const picked = await api.pickDownloadFolder(destinationDir || settings.defaultDownloadDir);
      if (picked) setDestinationDir(picked);
    } catch (err) {
      setError(errorMessage(err));
    }
  };

  const pickTorrentFile = async () => {
    if (!onOpenTorrentFile) return;
    try {
      const picked = await open({
        title: t('openTorrentFile'),
        multiple: false,
        directory: false,
        filters: [{ name: 'Torrent', extensions: ['torrent'] }],
      });
      if (typeof picked === 'string' && picked.trim()) {
        onOpenTorrentFile(picked);
      }
    } catch (err) {
      setError(errorMessage(err));
    }
  };

  const missingMediaTools = useMemo(() => {
    if (resolved?.kind === 'mediaToolMissing') {
      const list = resolved.missingTools?.length ? resolved.missingTools : ['yt-dlp', 'ffmpeg'];
      return list;
    }
    if (resolved?.kind === 'media') {
      if (resolved.missingTools && resolved.missingTools.length > 0) {
        return resolved.missingTools;
      }
      const missing: string[] = [];
      for (const id of ['ffmpeg', 'ffprobe', 'quickjs']) {
        const comp = components.find((c) => c.id === id);
        if (comp && !isComponentUsable(comp)) {
          missing.push(id);
        }
      }
      return missing;
    }
    return [];
  }, [resolved, components]);

  const installTools = async (ids: string[]) => {
    setError('');
    await downloadComponents(async () => {
      for (const id of ids) {
        await api.downloadComponent(id);
      }
    });
    if (urlInput.trim()) {
      await resolveLink(urlInput);
    }
  };

  const ensureDestinationDir = async (): Promise<string | null> => {
    const existing = (destinationDir || settings.defaultDownloadDir || '').trim();
    if (existing) return existing;
    const picked = await api.pickDownloadFolder(null);
    if (picked) setDestinationDir(picked);
    return picked;
  };

  const handleDownloadHttp = async () => {
    if (!resolved || (resolved.kind !== 'directHttp' && resolved.kind !== 'cloudPublic')) return;
    setSubmitting(true);
    setError('');
    try {
      const dest = await ensureDestinationDir();
      if (!dest) {
        setSubmitting(false);
        return;
      }
      await api.enqueueHttpDownload({
        url: resolved.kind === 'directHttp' ? resolved.directUrl || resolved.originalUrl : resolved.originalUrl,
        fileName: resolved.fileName,
        destinationDir: dest,
        sizeBytes: resolved.sizeBytes,
        engineKind: resolved.kind === 'cloudPublic' ? 'cloudPublic' : 'publicHTTP',
        providerLabel: resolved.providerName,
        isFolder: resolved.kind === 'cloudPublic' ? resolved.isFolder : false,
      });
      onEnqueued();
      onClose();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setSubmitting(false);
    }
  };

  const handleOpenBuiltInBrowser = async (url: string) => {
    setError('');
    try {
      const dest = (destinationDir || settings.defaultDownloadDir || '').trim() || null;
      await api.openBrowserDownload(url, dest);
      onClose();
    } catch (err) {
      setError(errorMessage(err));
    }
  };

  const handleDownloadMedia = async () => {
    if (!resolved || resolved.kind !== 'media') return;
    const meta = resolved.metadata;
    const isPhotoPost = Boolean(meta.isPhotoPost);
    const photoItems = meta.photoItems ?? [];
    const isPlaylist = !isPhotoPost && meta.playlistItems.length > 0;
    const items = isPhotoPost
      ? photoItems.length > 0
        ? photoItems
            .map((it, idx) => ({ it, idx }))
            .filter(({ it }) => selectedPhotoIds.has(it.id))
            .map(({ it, idx }) => ({
              url: it.url || meta.sourceUrl,
              title: it.title,
              thumbnailUrl: it.thumbnailUrl ?? meta.thumbnailUrl ?? null,
              platformName: meta.platformName,
              photoIndex: it.photoIndex ?? idx + 1,
            }))
        : [
            {
              url: meta.sourceUrl,
              title: meta.title,
              thumbnailUrl: meta.thumbnailUrl ?? null,
              platformName: meta.platformName,
              photoIndex: 1,
            },
          ]
      : isPlaylist
        ? meta.playlistItems
            .filter((it) => selectedPlaylistIds.has(it.id))
            .map((it) => ({
              url: it.url,
              title: it.title,
              thumbnailUrl: it.thumbnailUrl ?? meta.thumbnailUrl ?? null,
              platformName: meta.platformName,
            }))
        : [
            {
              url: meta.sourceUrl,
              title: meta.title,
              thumbnailUrl: meta.thumbnailUrl ?? null,
              platformName: meta.platformName,
            },
          ];
    if (items.length === 0) return;

    setSubmitting(true);
    setError('');
    try {
      const dest = await ensureDestinationDir();
      if (!dest) {
        setSubmitting(false);
        return;
      }
      await api.enqueueMediaDownloads({
        items,
        destinationDir: dest,
        options: {
          ...mediaOpts,
          wavSampleRate:
            mediaOpts.mode === 'audio' && mediaOpts.audioFormat === 'wav'
              ? mediaOpts.wavSampleRate ?? 48000
              : null,
          wavChannels:
            mediaOpts.mode === 'audio' && mediaOpts.audioFormat === 'wav'
              ? mediaOpts.wavChannels ?? 2
              : null,
          liveDurationSeconds: meta.isLive ? mediaOpts.liveDurationSeconds ?? 1800 : null,
        },
      });
      onEnqueued();
      onClose();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setSubmitting(false);
    }
  };

  const handleReceiveP2p = async () => {
    if (!resolved || resolved.kind !== 'p2pShare') return;
    try {
      const dest = await ensureDestinationDir();
      if (!dest) return;
      onStartP2pReceive(
        {
          sessionId: resolved.sessionId,
          secret: resolved.secret,
          signalingOrigin: resolved.signalingOrigin,
        },
        dest,
      );
      onClose();
    } catch (err) {
      setError(errorMessage(err));
    }
  };

  const renderComponentInstallProgress = () => {
    const activeEntries = Object.values(componentProgress).filter((p) => p.stage !== 'done');
    if (!componentDownloading && activeEntries.length === 0) return null;
    return (
      <div className="component-progress">
        {activeEntries.map((p) => (
          <div key={p.id}>
            <progress
              aria-label={`${p.id}: ${p.stage}`}
              {...(p.totalBytes ? { value: p.downloadedBytes, max: p.totalBytes } : {})}
            />
            <small>
              {p.id} · {p.stage} · {formatBytes(p.downloadedBytes)}
              {p.totalBytes ? ` / ${formatBytes(p.totalBytes)}` : ''}
            </small>
          </div>
        ))}
        {activeEntries.length === 0 && <small>{t('installingTools')}</small>}
      </div>
    );
  };

  const renderDestPicker = () => (
    <div className="dest-row">
      <FolderOpen size={15} className="muted" />
      <span className="path" title={destinationDir || t('defaultFolder')}>
        {destinationDir || t('defaultFolder')}
      </span>
      <button type="button" onClick={() => void pickDestination()}>
        {t('chooseFolder')}
      </button>
    </div>
  );

  return (
    <div className="modal-backdrop" onMouseDown={(e) => { if (e.target === e.currentTarget) onClose(); }}>
      <div className="modal modal-wide" role="dialog" aria-modal="true" aria-label={t('downloadFromLink')}>
        <div className="modal-header">
          <h2>{t('downloadFromLink')}</h2>
          <button type="button" className="round-button sm" aria-label={t('close')} onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <form
          onSubmit={(e) => {
            e.preventDefault();
            void resolveLink(urlInput);
          }}
        >
          <div className="input-with-button">
            <input
              ref={inputRef}
              type="text"
              value={urlInput}
              onChange={(e) => handleUrlChange(e.target.value)}
              placeholder={t('pasteLinkPlaceholder')}
              autoFocus
            />
            <button type="submit" className="primary" disabled={resolving || !urlInput.trim()}>
              {resolving ? t('resolving') : t('resolve')}
            </button>
            {onOpenTorrentFile && (
              <button
                type="button"
                disabled={resolving}
                title={t('openTorrentFile')}
                aria-label={t('openTorrentFile')}
                onClick={() => void pickTorrentFile()}
              >
                <FileDown size={14} style={{ verticalAlign: 'middle', marginRight: 4 }} />
                .torrent
              </button>
            )}
          </div>
        </form>

        {error && (
          <p className="error-text selectable" role="alert" style={{ marginTop: 10 }}>
            {error}
          </p>
        )}

        {/* Direct HTTP or Cloud Public */}
        {resolved && (resolved.kind === 'directHttp' || resolved.kind === 'cloudPublic') && (
          <div className="preview-card">
            <div className="media-meta">
              <div className="media-meta-row" style={{ marginBottom: 6 }}>
                <span className="badge accent">
                  <Link2 size={11} /> {resolved.providerName}
                </span>
                {resolved.kind === 'cloudPublic' && resolved.isFolder && (
                  <span className="badge">
                    <Folder size={11} /> {t('folder')}
                  </span>
                )}
                {resolved.supportsResume && <span className="badge green-badge">{t('supportsResume')}</span>}
                {resolved.sizeBytes != null && <span>{formatBytes(resolved.sizeBytes)}</span>}
              </div>
              <h3 title={resolved.fileName}>{resolved.fileName}</h3>
            </div>

            {resolved.warning && (
              <div className="banner-warn">
                <span>{resolved.warning}</span>
                {resolved.kind === 'cloudPublic' && resolved.isFolder && (
                  <>
                    <small className="muted">{t('browserDownloadHint')}</small>
                    <div className="toolbar" style={{ marginBottom: 0 }}>
                      <button
                        type="button"
                        className="primary"
                        onClick={() => void handleOpenBuiltInBrowser(resolved.originalUrl)}
                      >
                        <Globe size={13} style={{ verticalAlign: 'middle', marginRight: 5 }} />
                        {t('openBuiltInBrowser')}
                      </button>
                      <button
                        type="button"
                        onClick={() => {
                          void api.openUrl(resolved.originalUrl);
                          onClose();
                        }}
                      >
                        <ExternalLink size={13} style={{ verticalAlign: 'middle', marginRight: 5 }} />
                        {t('openSystemBrowser')}
                      </button>
                    </div>
                  </>
                )}
              </div>
            )}

            {renderDestPicker()}

            <div className="modal-actions" style={{ marginTop: 4 }}>
              <button type="button" onClick={onClose}>
                {t('cancel')}
              </button>
              <button
                type="button"
                className="primary"
                disabled={submitting}
                onClick={() => void handleDownloadHttp()}
              >
                {t('download')}
              </button>
            </div>
          </div>
        )}

        {/* Media (yt-dlp) */}
        {resolved && resolved.kind === 'media' && (
          <div className="preview-card">
            <div className="media-header">
              {resolved.metadata.thumbnailUrl && (
                <img
                  className="media-thumb"
                  src={resolved.metadata.thumbnailUrl}
                  alt=""
                  referrerPolicy="no-referrer"
                />
              )}
              <div className="media-meta">
                <h3>{resolved.metadata.title}</h3>
                <div className="media-meta-row">
                  <span className="badge accent">{resolved.metadata.platformName}</span>
                  {resolved.metadata.isPhotoPost && (
                    <span className="badge green-badge">
                      <ImageIcon size={11} /> {t('photoPost')}
                    </span>
                  )}
                  {resolved.metadata.author && <span>{resolved.metadata.author}</span>}
                  {resolved.metadata.durationSeconds != null && !resolved.metadata.isPhotoPost && (
                    <span>{formatEta(resolved.metadata.durationSeconds)}</span>
                  )}
                  {resolved.metadata.isLive && <span className="badge">LIVE</span>}
                </div>
              </div>
            </div>

            {missingMediaTools.length > 0 && (
              <div className="banner-warn">
                <span>{t('missingOptionalToolsWarn')}</span>
                <div className="toolbar" style={{ marginBottom: 0 }}>
                  <button
                    type="button"
                    className="primary"
                    disabled={componentDownloading}
                    onClick={() => void installTools(missingMediaTools)}
                  >
                    {t('installMissingTools')} ({missingMediaTools.join(', ')})
                  </button>
                </div>
                {renderComponentInstallProgress()}
              </div>
            )}

            {!resolved.metadata.isPhotoPost && (
              <>
            {/* Video | Audio toggle */}
            <div className="segmented" role="tablist">
              {(['video', 'audio'] as MediaDownloadMode[]).map((mode) => (
                <button
                  key={mode}
                  type="button"
                  role="tab"
                  aria-selected={mediaOpts.mode === mode}
                  className={`seg-btn ${mediaOpts.mode === mode ? 'active' : ''}`}
                  onClick={() => setMediaOpts((o) => ({ ...o, mode }))}
                >
                  {mode === 'video' ? t('video') : t('audio')}
                </button>
              ))}
            </div>

            {/* Format options */}
            <div className="options-grid">
              {mediaOpts.mode === 'video' ? (
                <>
                  <label>
                    {t('quality')}
                    <select
                      value={mediaOpts.qualityId}
                      onChange={(e) => setMediaOpts((o) => ({ ...o, qualityId: e.target.value }))}
                    >
                      {resolved.metadata.videoQualities.length === 0 ? (
                        <option value="max">{t('maximumQuality')}</option>
                      ) : (
                        resolved.metadata.videoQualities.map((q) => {
                          const parts = [q.id === 'max' ? t('maximumQuality') : q.label];
                          if (q.fps && q.fps > 30) parts.push(`${q.fps}fps`);
                          if (q.estimatedSizeBytes) parts.push(`~${formatBytes(q.estimatedSizeBytes)}`);
                          return (
                            <option key={q.id} value={q.id}>
                              {parts.join(' · ')}
                            </option>
                          );
                        })
                      )}
                    </select>
                  </label>
                  <label>
                    {t('container')}
                    <select
                      value={mediaOpts.videoContainer}
                      onChange={(e) =>
                        setMediaOpts((o) => ({
                          ...o,
                          videoContainer: e.target.value as MediaVideoContainer,
                        }))
                      }
                    >
                      {(resolved.metadata.availableContainers.length > 0
                        ? resolved.metadata.availableContainers
                        : (['auto', 'mp4', 'mkv', 'webm'] as MediaVideoContainer[])
                      ).map((c) => (
                        <option key={c} value={c}>
                          {c === 'auto' ? 'Auto' : c.toUpperCase()}
                        </option>
                      ))}
                    </select>
                  </label>
                </>
              ) : (
                <>
                  <label>
                    {t('audioFormat')}
                    <select
                      value={mediaOpts.audioFormat}
                      onChange={(e) =>
                        setMediaOpts((o) => ({
                          ...o,
                          audioFormat: e.target.value as MediaAudioFormat,
                        }))
                      }
                    >
                      <option value="original">{t('original')}</option>
                      <option value="mp3">MP3</option>
                      <option value="m4a">M4A</option>
                      <option value="flac">FLAC</option>
                      <option value="wav">WAV</option>
                    </select>
                  </label>

                  {mediaOpts.audioFormat === 'mp3' && (
                    <label>
                      {t('mp3Bitrate')}
                      <select
                        value={mediaOpts.mp3BitrateKbps}
                        onChange={(e) =>
                          setMediaOpts((o) => ({ ...o, mp3BitrateKbps: Number(e.target.value) }))
                        }
                      >
                        {[320, 256, 192, 128].map((b) => (
                          <option key={b} value={b}>
                            {b} kbps
                          </option>
                        ))}
                      </select>
                    </label>
                  )}

                  {mediaOpts.audioFormat === 'wav' && (
                    <>
                      <label>
                        {t('sampleRate')}
                        <select
                          value={mediaOpts.wavSampleRate ?? 48000}
                          onChange={(e) =>
                            setMediaOpts((o) => ({ ...o, wavSampleRate: Number(e.target.value) }))
                          }
                        >
                          <option value={44100}>44.1 kHz</option>
                          <option value={48000}>48 kHz</option>
                          <option value={96000}>96 kHz</option>
                        </select>
                      </label>
                      <label>
                        {t('channels')}
                        <select
                          value={mediaOpts.wavChannels ?? 2}
                          onChange={(e) =>
                            setMediaOpts((o) => ({ ...o, wavChannels: Number(e.target.value) }))
                          }
                        >
                          <option value={2}>{t('stereo')}</option>
                          <option value={1}>{t('mono')}</option>
                        </select>
                      </label>
                    </>
                  )}
                </>
              )}

              {resolved.metadata.audioLanguages.length > 0 && (
                <label>
                  {t('audioLanguage')}
                  <select
                    value={mediaOpts.audioLanguage ?? ''}
                    onChange={(e) =>
                      setMediaOpts((o) => ({ ...o, audioLanguage: e.target.value || null }))
                    }
                  >
                    <option value="">{t('defaultTrack')}</option>
                    {resolved.metadata.audioLanguages.map((lang) => (
                      <option key={lang.code} value={lang.code}>
                        {lang.label}
                      </option>
                    ))}
                  </select>
                </label>
              )}

              {resolved.metadata.isLive && (
                <label>
                  {t('liveDuration')} ({t('minutes')})
                  <input
                    type="number"
                    min={1}
                    max={240}
                    value={Math.round((mediaOpts.liveDurationSeconds ?? 1800) / 60)}
                    onChange={(e) => {
                      const mins = Math.max(1, Math.min(240, Number(e.target.value) || 30));
                      setMediaOpts((o) => ({ ...o, liveDurationSeconds: mins * 60 }));
                    }}
                  />
                </label>
              )}
            </div>

            {/* Subtitles & Cover toggles */}
            <div className="toggles-row">
              {resolved.metadata.hasSubtitles && (
                <label className="inline-check">
                  <input
                    type="checkbox"
                    checked={mediaOpts.includeSubtitles}
                    onChange={(e) =>
                      setMediaOpts((o) => ({ ...o, includeSubtitles: e.target.checked }))
                    }
                  />
                  <span>{t('includeSubtitles')}</span>
                </label>
              )}
              {mediaOpts.includeSubtitles &&
                resolved.metadata.subtitleLanguages &&
                resolved.metadata.subtitleLanguages.length > 0 && (
                  <select
                    style={{ width: 'auto', padding: '4px 8px', fontSize: 12 }}
                    value={mediaOpts.subtitleLanguage ?? ''}
                    onChange={(e) =>
                      setMediaOpts((o) => ({ ...o, subtitleLanguage: e.target.value || null }))
                    }
                  >
                    {resolved.metadata.subtitleLanguages.map((code) => (
                      <option key={code} value={code}>
                        {code}
                      </option>
                    ))}
                  </select>
                )}
              <label className="inline-check">
                <input
                  type="checkbox"
                  checked={mediaOpts.includeThumbnail}
                  onChange={(e) =>
                    setMediaOpts((o) => ({ ...o, includeThumbnail: e.target.checked }))
                  }
                />
                <span>{t('includeThumbnail')}</span>
              </label>
            </div>
              </>
            )}

            {/* Photo post items */}
            {resolved.metadata.isPhotoPost &&
              resolved.metadata.photoItems &&
              resolved.metadata.photoItems.length > 0 && (
                <div>
                  <div className="toolbar" style={{ marginBottom: 6 }}>
                    <strong style={{ fontSize: 12.5 }}>
                      {t('photoItemsSelected', { count: selectedPhotoIds.size })} (
                      {selectedPhotoIds.size}/{resolved.metadata.photoItems.length})
                    </strong>
                    <button
                      type="button"
                      style={{ padding: '4px 8px', fontSize: 11.5 }}
                      onClick={() =>
                        setSelectedPhotoIds(
                          new Set((resolved.metadata.photoItems ?? []).map((it) => it.id)),
                        )
                      }
                    >
                      {t('selectAll')}
                    </button>
                    <button
                      type="button"
                      style={{ padding: '4px 8px', fontSize: 11.5 }}
                      onClick={() => setSelectedPhotoIds(new Set())}
                    >
                      {t('deselectAll')}
                    </button>
                  </div>
                  <div className="check-list">
                    {resolved.metadata.photoItems.map((item) => {
                      const checked = selectedPhotoIds.has(item.id);
                      return (
                        <label key={item.id} className="check-row">
                          <input
                            type="checkbox"
                            checked={checked}
                            onChange={(e) => {
                              setSelectedPhotoIds((prev) => {
                                const next = new Set(prev);
                                if (e.target.checked) next.add(item.id);
                                else next.delete(item.id);
                                return next;
                              });
                            }}
                          />
                          {item.thumbnailUrl && (
                            <img
                              src={item.thumbnailUrl}
                              alt=""
                              referrerPolicy="no-referrer"
                              style={{
                                width: 32,
                                height: 32,
                                borderRadius: 4,
                                objectFit: 'cover',
                                flex: 'none',
                              }}
                            />
                          )}
                          <span className="check-row-name" title={item.title}>
                            {item.title}
                          </span>
                        </label>
                      );
                    })}
                  </div>
                </div>
              )}

            {/* Playlist / Channel items */}
            {!resolved.metadata.isPhotoPost && resolved.metadata.playlistItems.length > 0 && (
              <div>
                <div className="toolbar" style={{ marginBottom: 6 }}>
                  <strong style={{ fontSize: 12.5 }}>
                    {t('playlistItems')} ({selectedPlaylistIds.size}/{resolved.metadata.playlistItems.length})
                  </strong>
                  <button
                    type="button"
                    style={{ padding: '4px 8px', fontSize: 11.5 }}
                    onClick={() =>
                      setSelectedPlaylistIds(
                        new Set(resolved.metadata.playlistItems.map((it) => it.id)),
                      )
                    }
                  >
                    {t('selectAll')}
                  </button>
                  <button
                    type="button"
                    style={{ padding: '4px 8px', fontSize: 11.5 }}
                    onClick={() => setSelectedPlaylistIds(new Set())}
                  >
                    {t('deselectAll')}
                  </button>
                </div>
                <div className="check-list">
                  {resolved.metadata.playlistItems.map((item) => {
                    const checked = selectedPlaylistIds.has(item.id);
                    return (
                      <label key={item.id} className="check-row">
                        <input
                          type="checkbox"
                          checked={checked}
                          onChange={(e) => {
                            setSelectedPlaylistIds((prev) => {
                              const next = new Set(prev);
                              if (e.target.checked) next.add(item.id);
                              else next.delete(item.id);
                              return next;
                            });
                          }}
                        />
                        <span className="check-row-name" title={item.title}>
                          {item.title}
                        </span>
                        {item.durationSeconds != null && (
                          <span className="check-row-size">{formatEta(item.durationSeconds)}</span>
                        )}
                      </label>
                    );
                  })}
                </div>
              </div>
            )}

            {renderDestPicker()}

            <div className="modal-actions" style={{ marginTop: 4 }}>
              <button type="button" onClick={onClose}>
                {t('cancel')}
              </button>
              <button
                type="button"
                className="primary"
                disabled={
                  submitting ||
                  (resolved.metadata.isPhotoPost
                    ? (resolved.metadata.photoItems?.length ?? 0) > 0 && selectedPhotoIds.size === 0
                    : resolved.metadata.playlistItems.length > 0 && selectedPlaylistIds.size === 0)
                }
                onClick={() => void handleDownloadMedia()}
              >
                {t('download')}
              </button>
            </div>
          </div>
        )}

        {/* MediaToolMissing */}
        {resolved && resolved.kind === 'mediaToolMissing' && (
          <div className="preview-card">
            <div className="banner-warn">
              <strong>{t('missingMediaToolsTitle')} ({resolved.platformName})</strong>
              <span>{t('missingMediaToolsDesc')}</span>
            </div>
            {renderComponentInstallProgress()}
            <div className="modal-actions" style={{ marginTop: 4 }}>
              <button type="button" onClick={onClose}>
                {t('cancel')}
              </button>
              <button
                type="button"
                className="primary"
                disabled={componentDownloading}
                onClick={() => void installTools(missingMediaTools)}
              >
                {componentDownloading ? t('installingTools') : t('installYtDlpFfmpeg')}
              </button>
            </div>
          </div>
        )}

        {/* Magnet link handoff */}
        {resolved && resolved.kind === 'magnet' && (
          <div className="preview-card">
            <div className="media-meta">
              <div className="media-meta-row" style={{ marginBottom: 6 }}>
                <span className="badge accent">
                  <Magnet size={11} /> Magnet
                </span>
                <span className="badge">{resolved.infoHash.slice(0, 12)}…</span>
              </div>
              <h3>{resolved.displayName || resolved.infoHash}</h3>
              <p className="modal-copy">{t('magnetDetectedDesc')}</p>
            </div>
            <div className="modal-actions" style={{ marginTop: 4 }}>
              <button type="button" onClick={onClose}>
                {t('cancel')}
              </button>
              <button
                type="button"
                className="primary"
                onClick={() => {
                  const uri = resolved.rawUri;
                  onClose();
                  onOpenMagnet(uri);
                }}
              >
                {t('openInTorrentModal')}
              </button>
            </div>
          </div>
        )}

        {/* P2P Share link */}
        {resolved && resolved.kind === 'p2pShare' && (
          <div className="preview-card">
            <div className="media-meta">
              <div className="media-meta-row" style={{ marginBottom: 6 }}>
                <span className="badge green-badge">
                  <ShieldCheck size={11} /> E2EE P2P
                </span>
                <span className="badge">
                  <Radio size={11} /> {resolved.sessionId.slice(0, 10)}…
                </span>
              </div>
              <h3>{t('p2pShareDetected')}</h3>
              <p className="modal-copy">{t('p2pShareDetectedDesc')}</p>
            </div>

            {renderDestPicker()}

            <div className="modal-actions" style={{ marginTop: 4 }}>
              <button type="button" onClick={onClose}>
                {t('cancel')}
              </button>
              <button type="button" className="primary" onClick={() => void handleReceiveP2p()}>
                {t('receiveNow')}
              </button>
            </div>
          </div>
        )}

        {/* HTML Page */}
        {resolved && resolved.kind === 'htmlPage' && (
          <div className="preview-card">
            <div className="media-meta">
              <div className="media-meta-row" style={{ marginBottom: 6 }}>
                <span className="badge">
                  <Globe size={11} /> HTML
                </span>
              </div>
              <h3>{resolved.title || t('htmlPageDetected')}</h3>
              <p className="modal-copy">
                {resolved.warning ||
                  'To get this file, open the cloud page and click its download button.'}
              </p>
              <p className="muted" style={{ fontSize: 12, margin: '4px 0 0' }}>
                {t('browserDownloadHint')}
              </p>
            </div>

            {renderDestPicker()}

            <div className="modal-actions" style={{ marginTop: 4 }}>
              <button type="button" onClick={onClose}>
                {t('cancel')}
              </button>
              <button
                type="button"
                onClick={() => {
                  if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
                    void navigator.clipboard.writeText(urlInput.trim() || resolved.originalUrl);
                  }
                }}
              >
                {t('copyLink')}
              </button>
              <button
                type="button"
                className="primary"
                onClick={() => void handleOpenBuiltInBrowser(resolved.originalUrl)}
              >
                <Globe size={13} style={{ verticalAlign: 'middle', marginRight: 5 }} />
                {t('openBuiltInBrowser')}
              </button>
            </div>
          </div>
        )}

        {/* Typed Link Issue */}
        {resolved && resolved.kind === 'linkIssue' && (
          <div className="preview-card">
            <div className="banner-warn">
              <span>
                {resolved.disposition.kind === 'accessDeniedOrRemoved'
                  ? resolved.disposition.reason
                  : resolved.disposition.kind === 'networkUnavailable' ||
                      resolved.disposition.kind === 'policyBlocked'
                    ? resolved.disposition.message
                    : ''}
              </span>
            </div>
            <div className="modal-actions" style={{ marginTop: 8 }}>
              <button type="button" onClick={onClose}>
                {t('close')}
              </button>
              {urlInput.trim() && (
                <button
                  type="button"
                  onClick={() => {
                    if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
                      void navigator.clipboard.writeText(urlInput.trim());
                    }
                  }}
                >
                  {t('copyLink')}
                </button>
              )}
              {resolved.disposition.kind === 'networkUnavailable' && (
                <button type="button" className="primary" onClick={() => void resolveLink(urlInput)}>
                  {t('retry')}
                </button>
              )}
              {resolved.disposition.kind === 'accessDeniedOrRemoved' &&
                resolved.disposition.pageUrl && (
                  <button
                    type="button"
                    className="primary"
                    onClick={() => {
                      if (
                        resolved.disposition.kind === 'accessDeniedOrRemoved' &&
                        resolved.disposition.pageUrl
                      ) {
                        void handleOpenBuiltInBrowser(resolved.disposition.pageUrl);
                      }
                    }}
                  >
                    <Globe size={13} style={{ verticalAlign: 'middle', marginRight: 5 }} />
                    {t('openBuiltInBrowser')}
                  </button>
                )}
            </div>
          </div>
        )}

        {!resolved && (
          <div className="modal-actions">
            <button type="button" onClick={onClose}>
              {t('close')}
            </button>
          </div>
        )}
      </div>
    </div>
  );
}
