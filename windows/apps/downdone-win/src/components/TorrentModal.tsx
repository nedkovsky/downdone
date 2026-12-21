import { useCallback, useEffect, useMemo, useState } from 'react';
import { FileDown, FolderOpen, Lock, Magnet, ShieldAlert, X } from 'lucide-react';
import { api } from '../api/tauri';
import { createTranslator, fileCountNoun } from '../i18n/translations';
import { errorMessage } from './RenameAccountModal';
import { formatBytes } from '../utils/format';
import { isComponentUsable } from '../types/ipc';
import type {
  AppSettings,
  ComponentDownloadProgressDto,
  ComponentStatusDto,
  TorrentInspectionDto,
} from '../types/ipc';

export interface TorrentModalProps {
  settings: AppSettings;
  components: ComponentStatusDto[];
  componentProgress: Record<string, ComponentDownloadProgressDto>;
  componentDownloading: boolean;
  downloadComponents: (action: () => Promise<unknown>) => Promise<void>;
  onUpdateSettings: (next: AppSettings) => Promise<void>;
  initialTorrentPath?: string | null;
  initialMagnetUri?: string | null;
  onClose: () => void;
  onEnqueued: () => void;
}

export function TorrentModal({
  settings,
  components,
  componentProgress,
  componentDownloading,
  downloadComponents,
  onUpdateSettings,
  initialTorrentPath = null,
  initialMagnetUri = null,
  onClose,
  onEnqueued,
}: TorrentModalProps) {
  const t = createTranslator(settings.language);
  const [noticeAccepted, setNoticeAccepted] = useState(settings.torrentNoticeAccepted);
  const [magnetInput, setMagnetInput] = useState(initialMagnetUri ?? '');
  const [loading, setLoading] = useState(false);
  const [loadingLabel, setLoadingLabel] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState('');
  const [inspection, setInspection] = useState<TorrentInspectionDto | null>(null);
  const [selectedIndices, setSelectedIndices] = useState<Set<number>>(new Set());
  const [destinationDir, setDestinationDir] = useState<string>(settings.defaultDownloadDir ?? '');

  const aria2Comp = components.find((c) => c.id === 'aria2');
  const aria2Ready =
    (aria2Comp ? isComponentUsable(aria2Comp) : true) &&
    !(inspection?.aria2Missing ?? false);

  const inspectFile = useCallback(async (path: string) => {
    setLoading(true);
    setLoadingLabel('');
    setError('');
    setInspection(null);
    try {
      const dto = await api.inspectTorrentFile(path);
      setInspection(dto);
      setSelectedIndices(new Set(dto.metadata.files.map((f) => f.index)));
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setLoading(false);
    }
  }, []);

  const resolveMagnet = useCallback(
    async (uri: string) => {
      const trimmed = uri.trim();
      if (!trimmed) return;
      setLoading(true);
      setLoadingLabel(t('resolvingMagnet'));
      setError('');
      setInspection(null);
      try {
        const dto = await api.resolveMagnetMetadata(trimmed);
        setInspection(dto);
        setSelectedIndices(new Set(dto.metadata.files.map((f) => f.index)));
      } catch (err) {
        setError(errorMessage(err));
      } finally {
        setLoading(false);
        setLoadingLabel('');
      }
    },
    [t],
  );

  useEffect(() => {
    if (!noticeAccepted) return;
    if (initialTorrentPath) {
      void inspectFile(initialTorrentPath);
    } else if (initialMagnetUri) {
      setMagnetInput(initialMagnetUri);
      void resolveMagnet(initialMagnetUri);
    }
  }, [noticeAccepted, initialTorrentPath, initialMagnetUri, inspectFile, resolveMagnet]);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [onClose]);

  const selectedBytes = useMemo(() => {
    if (!inspection) return 0;
    return inspection.metadata.files
      .filter((f) => selectedIndices.has(f.index))
      .reduce((acc, f) => acc + f.sizeBytes, 0);
  }, [inspection, selectedIndices]);

  const acceptNotice = async () => {
    setNoticeAccepted(true);
    await onUpdateSettings({ ...settings, torrentNoticeAccepted: true });
  };

  const handlePickTorrent = async () => {
    setError('');
    try {
      const path = await api.pickTorrentFile();
      if (path) {
        setMagnetInput('');
        await inspectFile(path);
      }
    } catch (err) {
      setError(errorMessage(err));
    }
  };

  const handleInstallAria2 = async () => {
    setError('');
    await downloadComponents(() => api.downloadComponent('aria2'));
    if (magnetInput.trim() && !inspection) {
      await resolveMagnet(magnetInput);
    }
  };

  const handlePickDest = async () => {
    try {
      const picked = await api.pickDownloadFolder(destinationDir || settings.defaultDownloadDir);
      if (picked) setDestinationDir(picked);
    } catch (err) {
      setError(errorMessage(err));
    }
  };

  const handleDownload = async () => {
    if (!inspection || selectedIndices.size === 0) return;
    setSubmitting(true);
    setError('');
    try {
      const existingDest = (destinationDir || settings.defaultDownloadDir || '').trim();
      const dest = existingDest || (await api.pickDownloadFolder(null));
      if (!dest) {
        setSubmitting(false);
        return;
      }
      if (!existingDest) setDestinationDir(dest);
      const magnet = magnetInput.trim();
      await api.enqueueTorrentDownload({
        sourcePath: magnet || inspection.torrentPath,
        torrentMetadataPath: inspection.torrentPath || null,
        name: inspection.metadata.name,
        totalSizeBytes: selectedBytes,
        selectedFileIndices: Array.from(selectedIndices).sort((a, b) => a - b),
        destinationDir: dest,
      });
      onEnqueued();
      onClose();
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setSubmitting(false);
    }
  };

  const aria2Progress = componentProgress['aria2'];

  return (
    <div className="modal-backdrop" onMouseDown={(e) => { if (e.target === e.currentTarget) onClose(); }}>
      <div className="modal modal-wide" role="dialog" aria-modal="true" aria-label={t('torrentDownloadTitle')}>
        <div className="modal-header">
          <h2>{t('torrentDownloadTitle')}</h2>
          <button type="button" className="round-button sm" aria-label={t('close')} onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        {/* First-use BitTorrent privacy notice */}
        {!noticeAccepted ? (
          <div className="preview-card">
            <div className="toolbar" style={{ marginBottom: 0 }}>
              <ShieldAlert size={20} className="warning-text" />
              <strong>{t('torrentNoticeTitle')}</strong>
            </div>
            <p className="modal-copy" style={{ margin: 0 }}>
              {t('torrentNoticeBody')}
            </p>
            <div className="modal-actions" style={{ marginTop: 6 }}>
              <button type="button" onClick={onClose}>
                {t('cancel')}
              </button>
              <button type="button" className="primary" onClick={() => void acceptNotice()}>
                {t('torrentNoticeAccept')}
              </button>
            </div>
          </div>
        ) : (
          <>
            {!aria2Ready && (
              <div className="banner-warn" style={{ marginBottom: 12 }}>
                <span>{t('aria2MissingNotice')}</span>
                <div className="toolbar" style={{ marginBottom: 0 }}>
                  <button
                    type="button"
                    className="primary"
                    disabled={componentDownloading}
                    onClick={() => void handleInstallAria2()}
                  >
                    {componentDownloading ? t('installingTools') : t('installAria2')}
                  </button>
                </div>
                {aria2Progress && aria2Progress.stage !== 'done' && (
                  <div className="component-progress">
                    <progress
                      aria-label={`aria2: ${aria2Progress.stage}`}
                      {...(aria2Progress.totalBytes
                        ? { value: aria2Progress.downloadedBytes, max: aria2Progress.totalBytes }
                        : {})}
                    />
                    <small>
                      aria2 · {aria2Progress.stage} · {formatBytes(aria2Progress.downloadedBytes)}
                      {aria2Progress.totalBytes ? ` / ${formatBytes(aria2Progress.totalBytes)}` : ''}
                    </small>
                  </div>
                )}
              </div>
            )}

            <div className="toolbar">
              <button type="button" disabled={loading} onClick={() => void handlePickTorrent()}>
                <FileDown size={14} style={{ verticalAlign: 'middle', marginRight: 6 }} />
                {t('chooseTorrentFile')}
              </button>
            </div>

            <form
              onSubmit={(e) => {
                e.preventDefault();
                void resolveMagnet(magnetInput);
              }}
            >
              <div className="input-with-button">
                <input
                  type="text"
                  value={magnetInput}
                  onChange={(e) => setMagnetInput(e.target.value)}
                  placeholder={t('pasteMagnetPlaceholder')}
                />
                <button
                  type="submit"
                  className="primary"
                  disabled={loading || !aria2Ready || !magnetInput.trim()}
                >
                  <Magnet size={13} style={{ verticalAlign: 'middle', marginRight: 4 }} />
                  {t('resolveMagnet')}
                </button>
              </div>
            </form>

            {loading && (
              <div className="preview-card">
                <progress aria-label={loadingLabel || t('checking')} />
                <small>{loadingLabel || t('checking')}</small>
              </div>
            )}

            {error && (
              <p className="error-text selectable" role="alert" style={{ marginTop: 10 }}>
                {error}
              </p>
            )}

            {inspection && (
              <div className="preview-card">
                <div className="media-meta">
                  <div className="media-meta-row" style={{ marginBottom: 6 }}>
                    <span className="badge accent">
                      {t('infoHash')}: {inspection.metadata.infoHash.slice(0, 12)}
                    </span>
                    {inspection.metadata.isPrivate && (
                      <span className="badge">
                        <Lock size={11} /> {t('privateTorrent')}
                      </span>
                    )}
                    <span>
                      {formatBytes(inspection.metadata.totalSizeBytes)} · {inspection.metadata.files.length}{' '}
                      {fileCountNoun(settings.language, inspection.metadata.files.length)}
                    </span>
                  </div>
                  <h3>{inspection.metadata.name}</h3>
                </div>

                {/* File selection checklist */}
                <div>
                  <div className="toolbar" style={{ marginBottom: 6 }}>
                    <strong style={{ fontSize: 12.5 }}>
                      {t('selectFilesToDownload')} ({selectedIndices.size}/{inspection.metadata.files.length} ·{' '}
                      {formatBytes(selectedBytes)})
                    </strong>
                    <button
                      type="button"
                      style={{ padding: '4px 8px', fontSize: 11.5 }}
                      onClick={() =>
                        setSelectedIndices(new Set(inspection.metadata.files.map((f) => f.index)))
                      }
                    >
                      {t('selectAll')}
                    </button>
                    <button
                      type="button"
                      style={{ padding: '4px 8px', fontSize: 11.5 }}
                      onClick={() => setSelectedIndices(new Set())}
                    >
                      {t('deselectAll')}
                    </button>
                  </div>
                  <div className="check-list">
                    {inspection.metadata.files.map((file) => {
                      const checked = selectedIndices.has(file.index);
                      return (
                        <label key={file.index} className="check-row">
                          <input
                            type="checkbox"
                            checked={checked}
                            onChange={(e) => {
                              setSelectedIndices((prev) => {
                                const next = new Set(prev);
                                if (e.target.checked) next.add(file.index);
                                else next.delete(file.index);
                                return next;
                              });
                            }}
                          />
                          <span className="check-row-name" title={file.path}>
                            {file.path}
                          </span>
                          <span className="check-row-size">{formatBytes(file.sizeBytes)}</span>
                        </label>
                      );
                    })}
                  </div>
                </div>

                <div className="dest-row">
                  <FolderOpen size={15} className="muted" />
                  <span className="path" title={destinationDir || t('defaultFolder')}>
                    {destinationDir || t('defaultFolder')}
                  </span>
                  <button type="button" onClick={() => void handlePickDest()}>
                    {t('chooseFolder')}
                  </button>
                </div>

                <div className="modal-actions" style={{ marginTop: 4 }}>
                  <button type="button" onClick={onClose}>
                    {t('cancel')}
                  </button>
                  <button
                    type="button"
                    className="primary"
                    disabled={submitting || !aria2Ready || selectedIndices.size === 0}
                    onClick={() => void handleDownload()}
                  >
                    {t('startDownload')}
                  </button>
                </div>
              </div>
            )}

            {!inspection && !loading && (
              <div className="modal-actions">
                <button type="button" onClick={onClose}>
                  {t('close')}
                </button>
              </div>
            )}
          </>
        )}
      </div>
    </div>
  );
}
