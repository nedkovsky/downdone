import { useEffect, useRef, useState } from 'react';
import { Check, Copy, File, FileDown, Folder, Link, Monitor, QrCode, Shield, Smartphone, StickyNote, Upload, Wifi, X } from 'lucide-react';
import { api } from '../api/tauri';
import { usePhonePairingCode } from '../components/PhonePairingCode';
import { createTranslator } from '../i18n/translations';
import { formatBytes, formatSpeed } from '../utils/format';
import { TorrentPrivacyIcons } from '../components/TorrentPrivacyIcons';
import type { CreatedTorrentShareDto, DownloadJobDto, LanFtpSettings, LanMobileSnapshot, LanNote, LanSnapshot, Language, ShareFileDetails } from '../types/ipc';
import type { P2pSessionSnapshot, P2pSessionStatus } from '../p2p/session';

function pathParts(path: string) {
  const trimmed = path.replace(/[\\/]+$/, '');
  const boundary = Math.max(trimmed.lastIndexOf('\\'), trimmed.lastIndexOf('/'));
  return { name: trimmed.slice(boundary + 1) || path, parent: trimmed.slice(0, Math.max(0, boundary)) };
}

export interface ShareViewProps {
  lan: LanSnapshot | null;
  jobs: DownloadJobDto[];
  language: Language;
  stagedPaths: string[];
  isDragOver: boolean;
  phoneRequestPending: boolean;
  onStartPhonePairing: () => Promise<LanMobileSnapshot | null>;
  onChangeStagedPaths: (next: string[] | ((prev: string[]) => string[])) => void;
  p2pSender: P2pSessionSnapshot | null;
  p2pReceiver: P2pSessionSnapshot | null;
  onStartP2pSend: (paths: string[]) => Promise<void>;
  onCancelP2pSend: () => Promise<void>;
  onCancelP2pReceive: () => Promise<void>;
  onError: (e: unknown) => void;
}

export function ShareView({
  lan,
  jobs,
  language,
  stagedPaths,
  isDragOver,
  phoneRequestPending,
  onStartPhonePairing,
  onChangeStagedPaths,
  p2pSender,
  p2pReceiver,
  onStartP2pSend,
  onCancelP2pSend,
  onCancelP2pReceive,
  onError,
}: ShareViewProps) {
  const t = createTranslator(language);
  const [copiedKey, setCopiedKey] = useState<string | null>(null);
  const [mobile, setMobile] = useState<LanMobileSnapshot | null>(null);
  const [mobileAction, setMobileAction] = useState<'start' | 'send' | 'stop' | null>(null);
  const mobileRevision = useRef(0);
  const pairingPanel = useRef<HTMLDivElement>(null);

  const mobileQr = usePhonePairingCode(mobile?.qrUrl);

  // Torrent share state
  const [choosingTorrent, setChoosingTorrent] = useState(false);
  const [torrentSource, setTorrentSource] = useState<string>('');
  const [creatingTorrent, setCreatingTorrent] = useState(false);
  const [createdTorrent, setCreatedTorrent] = useState<CreatedTorrentShareDto | null>(null);
  const torrentPrivacy = jobs.find((job) => job.id === createdTorrent?.jobId)?.torrentPrivacy;

  useEffect(() => {
    if (mobileQr) pairingPanel.current?.scrollIntoView({ block: 'nearest' });
  }, [mobileQr]);

  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    void (async () => {
      unlisten = await api.onLanMobileEvent((event) => {
        if (disposed) return;
        mobileRevision.current += 1;
        setMobile(event);
      });
      if (disposed) {
        unlisten();
        return;
      }
      const revision = mobileRevision.current;
      const snapshot = await api.lanMobileGetState();
      if (!disposed && mobileRevision.current === revision) setMobile(snapshot);
    })().catch((error) => {
      if (!disposed) onError(error);
    });
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, [onError]);

  const [inspected, setInspected] = useState<{ paths: string[]; details: (ShareFileDetails | null)[] }>();
  const fileDetails = inspected?.paths === stagedPaths ? inspected.details : [];
  const selectedBytes = fileDetails.reduce((sum, file) => sum + (file?.sizeBytes ?? 0), 0);

  useEffect(() => {
    if (!stagedPaths.length) return;
    let canceled = false;
    void api.shareFileDetails(stagedPaths).then((details) => {
      if (!canceled) setInspected({ paths: stagedPaths, details });
    }).catch(() => {});
    return () => { canceled = true; };
  }, [stagedPaths]);

  const run = (action: () => Promise<unknown>) => {
    void action().catch(onError);
  };

  const connectPhone = () => run(async () => {
    setMobileAction('start');
    const revision = mobileRevision.current;
    try {
      const snapshot = await onStartPhonePairing();
      if (snapshot && mobileRevision.current === revision) setMobile(snapshot);
    } finally {
      setMobileAction(null);
    }
  });

  const stopPhone = () => run(async () => {
    setMobileAction('stop');
    try {
      await api.lanMobileStop();
    } finally {
      setMobileAction(null);
    }
  });

  const sendToPhone = () => run(async () => {
    setMobileAction('send');
    try {
      await api.lanMobileSend(stagedPaths);
    } finally {
      setMobileAction(null);
    }
  });

  const copyText = async (key: string, value: string) => {
    try {
      await navigator.clipboard.writeText(value);
      setCopiedKey(key);
      window.setTimeout(() => {
        setCopiedKey((curr) => (curr === key ? null : curr));
      }, 2200);
    } catch (e) {
      onError(e);
    }
  };

  const statusLabel = (status: P2pSessionStatus): string => {
    switch (status) {
      case 'preparing':
        return t('p2pStatusPreparing');
      case 'waiting':
        return t('p2pStatusWaiting');
      case 'connecting':
        return t('p2pStatusConnecting');
      case 'handshaking':
        return t('p2pStatusHandshaking');
      case 'transferring':
        return t('p2pStatusTransferring');
      case 'verifying':
        return t('p2pStatusVerifying');
      case 'completed':
        return t('p2pStatusCompleted');
      case 'cancelled':
        return t('p2pStatusCancelled');
      case 'failed':
        return t('p2pStatusFailed');
      default:
        return '';
    }
  };

  const lanStatusLabel = (status: string) => {
    switch (status) {
      case 'awaitingApproval': return t('p2pStatusWaiting');
      case 'preparing': return t('p2pStatusPreparing');
      case 'transferring': return t('p2pStatusTransferring');
      case 'completed': return t('p2pStatusCompleted');
      case 'failed': return t('p2pStatusFailed');
      case 'cancelled': return t('p2pStatusCancelled');
      case 'declined': return t('decline');
      default: return status;
    }
  };

  const senderActive =
    p2pSender != null &&
    ['preparing', 'waiting', 'connecting', 'handshaking', 'transferring', 'verifying'].includes(
      p2pSender.status,
    );

  const receiverActive =
    p2pReceiver != null &&
    ['connecting', 'handshaking', 'transferring', 'verifying'].includes(p2pReceiver.status);

  const addFiles = () =>
    run(async () => {
      const files = await api.lanPickFiles();
      if (files.length > 0) {
        onChangeStagedPaths((prev) => [...new Set([...prev, ...files])]);
      }
    });

  const addFolder = () =>
    run(async () => {
      const folder = await api.lanPickFolder();
      if (folder) {
        onChangeStagedPaths((prev) => [...new Set([...prev, folder])]);
      }
    });

  const handleCreateTorrent = async (source: string) => {
    if (!source || creatingTorrent) return;
    setCreatingTorrent(true);
    setCreatedTorrent(null);
    try {
      const dto = await api.createTorrentShare(source);
      setCreatedTorrent(dto);
      setChoosingTorrent(false);
    } catch (e) {
      onError(e);
    } finally {
      setCreatingTorrent(false);
    }
  };

  const transfers = lan?.transfers ?? [];
  const hasTransfers = transfers.length > 0 || createdTorrent ||
    (p2pSender && p2pSender.status !== 'idle') || (p2pReceiver && p2pReceiver.status !== 'idle');
  const hasConnectedLanDevices = (lan?.peers.some((peer) => peer.supportsNotes) ?? false) || Boolean(mobile?.peerName);

  return (
    <main className={phoneRequestPending ? 'page share-page share-request-pending' : 'page share-page'}>
      <div className="share-main-column">
      <section className={isDragOver ? 'share-drop-zone is-targeted' : 'share-drop-zone'} aria-label={t('shareSelectedFiles')}>
        {stagedPaths.length ? (
          <>
            <div className="share-section-heading">
              <div className="share-selection-heading">
                <h2>{t('shareSelectedFiles')}</h2>
                <span className="badge">{stagedPaths.length}{selectedBytes > 0 && ` · ${formatBytes(selectedBytes)}`}</span>
              </div>
              <div className="share-row-actions">
                <button type="button" onClick={addFiles}>{t('addFiles')}</button>
                <button type="button" onClick={addFolder}>{t('addFolder')}</button>
                <button type="button" onClick={() => onChangeStagedPaths([])}>{t('clearSelection')}</button>
              </div>
            </div>
            <ul className="share-rows">
              {stagedPaths.map((filePath, index) => {
                const { name, parent } = pathParts(filePath);
                const detail = fileDetails[index];
                const Icon = detail?.isDirectory ? Folder : File;
                return (
                  <li className="share-row" key={filePath}>
                    <Icon size={18} className="muted" aria-hidden="true" />
                    <div className="share-row-copy">
                      <strong title={filePath}>{name}</strong>
                      <small className="muted" title={parent}>{parent}</small>
                    </div>
                    {detail?.sizeBytes != null && <small className="muted">{formatBytes(detail.sizeBytes)}</small>}
                    <button type="button" aria-label={`${t('remove')} ${name}`}
                      onClick={() => onChangeStagedPaths((previous) => previous.filter((item) => item !== filePath))}>
                      <X size={15} aria-hidden="true" />
                    </button>
                  </li>
                );
              })}
            </ul>
            <p className="share-drop-hint">{t('dropMoreFiles')}</p>
          </>
        ) : (
          <div className="share-empty-selection">
            <Upload size={26} aria-hidden="true" />
            <h2>{t('dropFilesHere')}</h2>
            <div className="share-row-actions">
              <button type="button" onClick={addFiles}>{t('addFiles')}</button>
              <button type="button" onClick={addFolder}>{t('addFolder')}</button>
            </div>
          </div>
        )}
      </section>

      <section className="bento-card share-panel" aria-label={t('nearbyDevices')}>
        <div className="share-section-heading">
          <h2>{t('nearbyDevices')}</h2>
          {!mobile?.qrUrl && !mobile?.peerName && (
            <button type="button" className="mobile-share-action" disabled={mobileAction !== null} onClick={connectPhone}>
              <QrCode size={15} aria-hidden="true" /> {t('connectPhoneQr')}
            </button>
          )}
        </div>
        {lan?.discoveryError && <p className="error-text">{lan.discoveryError}</p>}
        {mobile?.error && <p className="error-text" role="status">{mobile.error}</p>}
        {mobileQr && (
          <div className="mobile-share-pairing" ref={pairingPanel}>
            <img src={mobileQr} alt={t('connectPhoneQr')} />
            <div>
              <p className="muted" role="status">{t('scanPhoneQr')}</p>
              <button type="button" disabled={mobileAction !== null} onClick={stopPhone}>{t('cancel')}</button>
            </div>
          </div>
        )}
        {!lan?.peers.length && !mobile?.peerName && !mobileQr && <p className="muted">{t('noNearbyDevices')}</p>}
        <ul className="share-rows">
          {lan?.peers.map((peer) => (
            <li className="share-row" key={peer.id}>
              <span className="share-device-icon"><Monitor size={17} aria-hidden="true" /></span>
              <div className="share-row-copy">
                <strong title={peer.name}>{peer.name}</strong>
                <small className="share-device-status">{peer.os === 'macos' ? 'macOS' : 'Windows'} · LAN</small>
              </div>
              <button type="button" className="primary" disabled={!stagedPaths.length}
                onClick={() => run(() => api.lanSendPaths(peer.id, stagedPaths))}>
                {t('send')}
              </button>
            </li>
          ))}
          {mobile?.peerName && (
            <li className="share-row">
              <span className="share-device-icon"><Smartphone size={17} aria-hidden="true" /></span>
              <div className="share-row-copy">
                <strong title={mobile.peerName}>{mobile.peerName}</strong>
                <small className="share-device-status">{t('phoneConnected')} · LAN</small>
              </div>
              <div className="share-row-actions">
                <button type="button" className="primary" disabled={!stagedPaths.length || mobileAction !== null}
                  onClick={sendToPhone}>{mobileAction === 'send' ? t('p2pStatusPreparing') : t('send')}</button>
                <button type="button" disabled={mobileAction !== null} onClick={stopPhone}>{t('disconnectPhone')}</button>
              </div>
            </li>
          )}
        </ul>
        <label className="share-local-visibility">
          <input type="checkbox" checked={lan?.receivingEnabled ?? false}
            onChange={(event) => run(() => api.lanSetReceiving(event.target.checked))} />
          {t('visibleOnLan')}
        </label>
      </section>

      <FtpReceiveControls language={language} onError={onError} />

      <section className="bento-card share-panel" aria-label={t('shareViaInternet')}>
        <div className="share-section-heading">
          <h2>{t('shareViaInternet')}</h2>
          <small className="muted">P2P</small>
        </div>
        <div className="share-internet-actions">
          <button type="button" className="primary" disabled={!stagedPaths.length || senderActive}
            onClick={() => run(() => onStartP2pSend(stagedPaths))}>
            <Link size={16} aria-hidden="true" /> {t('startSharing')}
          </button>
          <button type="button" disabled={!stagedPaths.length || creatingTorrent}
            onClick={() => stagedPaths.length === 1 ? void handleCreateTorrent(stagedPaths[0]) : setChoosingTorrent((open) => !open)}>
            <FileDown size={16} aria-hidden="true" /> {creatingTorrent ? t('creatingTorrent') : t('saveTorrent')}
          </button>
        </div>
        {choosingTorrent && stagedPaths.length > 1 && (
          <div className="share-torrent-picker">
            <label htmlFor="share-torrent-source">{t('torrentShareHint')}</label>
            <select id="share-torrent-source" value={stagedPaths.includes(torrentSource) ? torrentSource : stagedPaths[0]}
              onChange={(event) => setTorrentSource(event.target.value)}>
              {stagedPaths.map((filePath) => <option value={filePath} key={filePath}>{filePath}</option>)}
            </select>
            <button type="button" disabled={creatingTorrent}
              onClick={() => void handleCreateTorrent(stagedPaths.includes(torrentSource) ? torrentSource : stagedPaths[0])}>
              {t('createAndSeed')}
            </button>
          </div>
        )}
      </section>

      {hasTransfers && (
        <section className="bento-card share-panel" aria-label={t('transfers')}>
          <div className="share-section-heading"><h2>{t('transfers')}</h2></div>
          {transfers.slice().reverse().map((tr) => (
            <div className="share-transfer-row" key={tr.id}>
              <div className="share-section-heading">
                <div className="share-row-copy">
                  <strong>{tr.currentFile || (tr.direction === 'outgoing' ? t('toDevice') : t('fromDevice'))}</strong>
                  <small className="muted">
                    {tr.peerId === 'ftp' ? 'FTP' : tr.peerId === 'mobile'
                      ? mobile?.peerName ?? t('phone')
                      : lan?.peers.find((peer) => peer.id === tr.peerId)?.name ?? tr.peerId}
                    {' · '}{lanStatusLabel(tr.status)}
                  </small>
                </div>
                <span className="badge green-badge">LAN</span>
                {!['completed', 'failed', 'cancelled', 'declined'].includes(tr.status) && (
                  <button type="button" onClick={() => run(() => api.lanCancelTransfer(tr.id))}>{t('cancel')}</button>
                )}
              </div>
              {tr.status === 'transferring' && (
                tr.peerId === 'ftp' && !tr.totalBytes
                  ? <><progress /><small className="muted">{formatBytes(tr.bytesTransferred)}</small></>
                  : <progress max={tr.totalBytes || 1} value={tr.bytesTransferred} />
              )}
              {tr.error && <small className="error-text">{tr.error}</small>}
            </div>
          ))}
          {p2pSender && p2pSender.status !== 'idle' && (
            <div className="share-transfer-row">
              <div className="toolbar" style={{ marginBottom: 0 }}>
                <strong>{p2pSender.shareName || t('shareInternetTab')}</strong>
                <span className={`badge ${p2pSender.status === 'completed' ? 'green-badge' : 'accent'}`}>
                  {statusLabel(p2pSender.status)}
                </span>
                {p2pSender.fileCount > 0 && (
                  <span className="badge">
                    {p2pSender.fileCount} {p2pSender.fileCount === 1 ? t('file') : t('files')} ·{' '}
                    {formatBytes(p2pSender.totalBytes)}
                  </span>
                )}
              </div>

              {p2pSender.shareUrl && senderActive && (
                <div className="share-link-box">
                  <code>{p2pSender.shareUrl}</code>
                  <button
                    type="button"
                    className="primary"
                    onClick={() => void copyText('p2p-link', p2pSender.shareUrl!)}
                  >
                    {copiedKey === 'p2p-link' ? (
                      <>
                        <Check size={13} style={{ verticalAlign: 'middle', marginRight: 4 }} />
                        {t('copied')}
                      </>
                    ) : (
                      <>
                        <Copy size={13} style={{ verticalAlign: 'middle', marginRight: 4 }} />
                        {t('copyLink')}
                      </>
                    )}
                  </button>
                </div>
              )}

              {p2pSender.totalBytes > 0 &&
                ['transferring', 'verifying', 'completed'].includes(p2pSender.status) && (
                  <>
                    <progress max={p2pSender.totalBytes} value={p2pSender.bytesTransferred} />
                    <div className="toolbar metrics" style={{ marginBottom: 0 }}>
                      <span>
                        {formatBytes(p2pSender.bytesTransferred)} /{' '}
                        {formatBytes(p2pSender.totalBytes)}
                      </span>
                      {p2pSender.speedBytesPerSec != null && (
                        <span>{formatSpeed(p2pSender.speedBytesPerSec)}</span>
                      )}
                      {p2pSender.currentFile && <span>{p2pSender.currentFile}</span>}
                    </div>
                  </>
                )}

              {senderActive && <div className="banner-info">{t('keepOpenNotice')}</div>}

              {p2pSender.error && <p className="error-text selectable">{p2pSender.error}</p>}

              {senderActive && (
                <div className="toolbar" style={{ marginBottom: 0 }}>
                  <button className="danger" onClick={() => void onCancelP2pSend()}>
                    {t('stopSharing')}
                  </button>
                </div>
              )}
            </div>
          )}

          {/* Active P2P Receive Card (if user started receiving via LinkDownloadModal) */}
          {p2pReceiver && p2pReceiver.status !== 'idle' && (
            <div className="share-transfer-row">
              <div className="toolbar" style={{ marginBottom: 0 }}>
                <strong>{p2pReceiver.shareName || t('p2pShareDetected')}</strong>
                <span className={`badge ${p2pReceiver.status === 'completed' ? 'green-badge' : 'accent'}`}>
                  {statusLabel(p2pReceiver.status)}
                </span>
              </div>
              {p2pReceiver.totalBytes > 0 && (
                <>
                  <progress max={p2pReceiver.totalBytes} value={p2pReceiver.bytesTransferred} />
                  <div className="toolbar metrics" style={{ marginBottom: 0 }}>
                    <span>
                      {formatBytes(p2pReceiver.bytesTransferred)} /{' '}
                      {formatBytes(p2pReceiver.totalBytes)}
                    </span>
                    {p2pReceiver.speedBytesPerSec != null && (
                      <span>{formatSpeed(p2pReceiver.speedBytesPerSec)}</span>
                    )}
                  </div>
                </>
              )}
              {p2pReceiver.error && <p className="error-text selectable">{p2pReceiver.error}</p>}
              <div className="toolbar" style={{ marginBottom: 0 }}>
                {receiverActive && (
                  <button className="danger" onClick={() => void onCancelP2pReceive()}>
                    {t('cancel')}
                  </button>
                )}
                {p2pReceiver.publishedPath && (
                  <button onClick={() => run(() => api.revealInExplorer(p2pReceiver.publishedPath!))}>
                    {t('revealInExplorer')}
                  </button>
                )}
              </div>
            </div>
          )}
          {createdTorrent && (
            <div className="share-transfer-row">
              <div className="toolbar" style={{ marginBottom: 0 }}>
                <strong>{createdTorrent.name}</strong>
                {torrentPrivacy && <TorrentPrivacyIcons privacy={torrentPrivacy} language={language} />}
                <span className="badge green-badge">{t('seeding')}</span>
                <span className="badge">
                  {formatBytes(createdTorrent.totalSizeBytes)} · {createdTorrent.fileCount}{' '}
                  {createdTorrent.fileCount === 1 ? t('file') : t('files')}
                </span>
              </div>

              <div className="share-link-box">
                <code>{createdTorrent.magnetUri}</code>
                <button
                  type="button"
                  className="primary"
                  onClick={() => void copyText('magnet', createdTorrent.magnetUri)}
                >
                  {copiedKey === 'magnet' ? (
                    <>
                      <Check size={13} style={{ verticalAlign: 'middle', marginRight: 4 }} />
                      {t('copied')}
                    </>
                  ) : (
                    <>
                      <Copy size={13} style={{ verticalAlign: 'middle', marginRight: 4 }} />
                      {t('copyMagnet')}
                    </>
                  )}
                </button>
              </div>

              <div className="toolbar" style={{ marginBottom: 0 }}>
                <span className="badge">
                  {t('infoHash')}: {createdTorrent.infoHash}
                </span>
                <button onClick={() => run(() => api.revealInExplorer(createdTorrent.torrentPath))}>
                  {t('revealTorrentFile')}
                </button>
              </div>
            </div>
          )}
        </section>
      )}

      <details className="share-info">
        <summary><Shield size={15} aria-hidden="true" /> P2P · {t('shareTrust')}</summary>
        <p>{t('keepOpenNotice')}</p>
      </details>
      </div>

      <QuickNotesPanel
        notes={lan?.notes ?? []}
        hasConnectedDevices={hasConnectedLanDevices}
        language={language}
        onError={onError}
      />
    </main>
  );
}

const MAX_LAN_NOTES = 5;
const MAX_LAN_NOTE_CHARS = 5000;

function formatNoteTime(createdAtMs: number, language: Language, justNowLabel: string, now: number): string {
  const seconds = Math.max(0, Math.floor((now - createdAtMs) / 1000));
  if (seconds < 45) return justNowLabel;
  try {
    const rtf = new Intl.RelativeTimeFormat(language, { numeric: 'auto', style: 'narrow' });
    if (seconds < 3600) return rtf.format(-Math.floor(seconds / 60), 'minute');
    if (seconds < 86400) return rtf.format(-Math.floor(seconds / 3600), 'hour');
    return rtf.format(-Math.floor(seconds / 86400), 'day');
  } catch {
    return justNowLabel;
  }
}

function QuickNotesPanel({
  notes,
  hasConnectedDevices,
  language,
  onError,
}: {
  notes: LanNote[];
  hasConnectedDevices: boolean;
  language: Language;
  onError: (e: unknown) => void;
}) {
  const t = createTranslator(language);
  const [draft, setDraft] = useState('');
  const [busy, setBusy] = useState(false);
  const [copiedId, setCopiedId] = useState<string | null>(null);
  const [expandedIds, setExpandedIds] = useState<Record<string, boolean>>({});
  const [now, setNow] = useState(() => Date.now());

  useEffect(() => {
    const timer = window.setInterval(() => setNow(Date.now()), 30_000);
    return () => window.clearInterval(timer);
  }, []);

  const charCount = Array.from(draft).length;
  const limitReached = notes.length >= MAX_LAN_NOTES;
  const canPost = !busy && !limitReached && draft.trim().length > 0 && charCount <= MAX_LAN_NOTE_CHARS;

  const handleDraftChange = (value: string) => {
    const chars = Array.from(value);
    setDraft(chars.length > MAX_LAN_NOTE_CHARS ? chars.slice(0, MAX_LAN_NOTE_CHARS).join('') : value);
  };

  const handlePost = async () => {
    if (!canPost) return;
    setBusy(true);
    try {
      await api.lanAddNote(draft);
      setDraft('');
    } catch (e) {
      onError(e);
    } finally {
      setBusy(false);
    }
  };

  const handleDelete = async (id: string) => {
    try {
      await api.lanDeleteNote(id);
      setExpandedIds((prev) => {
        if (!prev[id]) return prev;
        const next = { ...prev };
        delete next[id];
        return next;
      });
    } catch (e) {
      onError(e);
    }
  };

  const handleCopy = async (note: LanNote) => {
    try {
      await navigator.clipboard.writeText(note.text);
      setCopiedId(note.id);
      window.setTimeout(() => {
        setCopiedId((curr) => (curr === note.id ? null : curr));
      }, 2000);
    } catch (e) {
      onError(e);
    }
  };

  return (
    <aside className="bento-card share-panel share-notes-panel" aria-label={t('quickNotes')}>
      <div className="share-section-heading">
        <div className="share-notes-title">
          <StickyNote size={16} aria-hidden="true" />
          <h2>{t('quickNotes')}</h2>
        </div>
        <span className="badge">{notes.length} / {MAX_LAN_NOTES}</span>
      </div>

      <div className="share-notes-composer">
        <textarea
          rows={5}
          value={draft}
          disabled={limitReached || busy}
          placeholder={t('quickNotesPlaceholder')}
          onChange={(event) => handleDraftChange(event.target.value)}
          onKeyDown={(event) => {
            if ((event.ctrlKey || event.metaKey) && event.key === 'Enter' && canPost) {
              event.preventDefault();
              void handlePost();
            }
          }}
        />
        <div className="share-notes-composer-footer">
          <span className={charCount >= MAX_LAN_NOTE_CHARS - 200 ? 'share-notes-counter is-warn' : 'share-notes-counter'}>
            {limitReached ? t('quickNotesLimitReached') : `${charCount} / ${MAX_LAN_NOTE_CHARS}`}
          </span>
          <button type="button" className="primary" disabled={!canPost} onClick={() => void handlePost()}>
            {t('postNote')}
          </button>
        </div>
      </div>

      {notes.length === 0 ? (
        <p className="muted">{t('quickNotesEmpty')}</p>
      ) : (
        <ul className="share-notes-list">
          {notes.map((note) => {
            const expanded = Boolean(expandedIds[note.id]);
            const isLong = note.text.length > 220 || note.text.split('\n').length > 5;
            const isCopied = copiedId === note.id;
            return (
              <li className="share-note-card" key={note.id}>
                <div className="share-note-top">
                  <div className={expanded ? 'share-note-text' : 'share-note-text is-clamped'}>
                    {note.text}
                  </div>
                  <div className="share-note-actions">
                    <button
                      type="button"
                      className={isCopied ? 'is-copied' : undefined}
                      onClick={() => void handleCopy(note)}
                    >
                      {isCopied ? t('copied') : t('copy')}
                    </button>
                    <button
                      type="button"
                      aria-label={t('deleteNote')}
                      title={t('deleteNote')}
                      onClick={() => void handleDelete(note.id)}
                    >
                      <X size={13} aria-hidden="true" />
                    </button>
                  </div>
                </div>
                <div className="share-note-footer">
                  <span className="share-note-meta">
                    {note.authorName} · {formatNoteTime(note.createdAtMs, language, t('justNow'), now)}
                  </span>
                  {isLong && (
                    <button
                      type="button"
                      className="share-note-toggle"
                      onClick={() => setExpandedIds((prev) => ({ ...prev, [note.id]: !prev[note.id] }))}
                    >
                      {expanded ? t('showLess') : t('showMore')}
                    </button>
                  )}
                </div>
              </li>
            );
          })}
        </ul>
      )}

      {!hasConnectedDevices && (
        <div className="share-notes-network-hint">
          <Wifi size={14} aria-hidden="true" />
          <span>{t('quickNotesNoDevicesHint')}</span>
        </div>
      )}
    </aside>
  );
}

function FtpReceiveControls({ language, onError }: Pick<ShareViewProps, 'language' | 'onError'>) {
  const t = createTranslator(language);
  const [settings, setSettings] = useState<LanFtpSettings | null>(null);
  const [busy, setBusy] = useState(true);
  const [passwordDraft, setPasswordDraft] = useState<string | null>(null);
  const validPassword = passwordDraft !== null && /^[!-~]{6,64}$/.test(passwordDraft);

  useEffect(() => {
    let active = true;
    void api.lanFtpGetState().then((snapshot) => {
      if (active) setSettings(snapshot);
    }).catch((error) => {
      if (active) onError(error);
    }).finally(() => {
      if (active) setBusy(false);
    });
    return () => { active = false; };
  }, [onError]);

  const run = async (action: () => Promise<void>) => {
    setBusy(true);
    try {
      await action();
    } catch (error) {
      onError(error);
    } finally {
      setBusy(false);
    }
  };

  const toggle = () => run(async () => {
    if (settings) {
      await api.lanFtpStop();
      setSettings(null);
    } else {
      const destination = await api.pickFolder();
      if (destination) setSettings(await api.lanFtpStart(destination));
    }
  });

  const changeFolder = () => run(async () => {
    const destination = await api.pickFolder(settings?.destination);
    if (destination) setSettings(await api.lanFtpSetDestination(destination));
  });

  const savePassword = () => run(async () => {
    if (!validPassword || passwordDraft === null) return;
    setSettings(await api.lanFtpSetPassword(passwordDraft));
    setPasswordDraft(null);
  });

  return (
    <section className="bento-card share-panel" aria-label="FTP">
      <div className="share-section-heading">
        <h2>FTP</h2>
        <button type="button" disabled={busy} onClick={() => void toggle()}>
          {settings ? t('stopFtp') : t('startFtp')}
        </button>
      </div>
      {settings && (
        <>
          <dl className="share-ftp-settings">
            <dt>{t('ftpServerAddress')}</dt><dd>{settings.host}</dd>
            <dt>{t('ftpPort')}</dt><dd>{settings.port}</dd>
            <dt>{t('ftpUsername')}</dt><dd>{settings.username}</dd>
            <dt>{t('ftpPassword')}</dt><dd>{settings.password}</dd>
            <dt>{t('ftpRemoteFolder')}</dt><dd>/</dd>
            <dt>{t('ftpSaveTo')}</dt><dd>{settings.destination}</dd>
          </dl>
          <small className="muted">{t('ftpPlaintext')}</small>
        </>
      )}
      <div className="share-ftp-actions">
        <button type="button" disabled={busy || passwordDraft !== null}
          onClick={() => setPasswordDraft('')}>{t('ftpChangePassword')}</button>
        {settings && <button type="button" disabled={busy}
          onClick={() => void changeFolder()}>{t('ftpChangeFolder')}</button>}
      </div>
      {passwordDraft !== null && (
        <form className="share-ftp-password" onSubmit={(event) => {
          event.preventDefault();
          if (validPassword && !busy) void savePassword();
        }}>
          <label>
            {t('ftpPassword')}
            <input type="password" value={passwordDraft} autoComplete="new-password"
              autoFocus maxLength={64} disabled={busy}
              onChange={(event) => setPasswordDraft(event.target.value)} />
          </label>
          <small className="muted">{t('ftpPasswordRules')}</small>
          {settings && <small className="muted">{t('ftpReconnectAfterPasswordChange')}</small>}
          <div className="share-ftp-actions">
            <button type="button" disabled={busy} onClick={() => setPasswordDraft(null)}>{t('cancel')}</button>
            <button type="submit" className="primary" disabled={!validPassword || busy}>{t('save')}</button>
          </div>
        </form>
      )}
    </section>
  );
}
