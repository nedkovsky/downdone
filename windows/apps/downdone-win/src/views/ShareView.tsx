import { useEffect, useState } from 'react';
import { Check, Copy, FolderOpen, Globe, Magnet, Radio, Wifi } from 'lucide-react';
import { api } from '../api/tauri';
import { createTranslator } from '../i18n/translations';
import { formatBytes, formatSpeed } from '../utils/format';
import type { CreatedTorrentShareDto, LanSnapshot, Language } from '../types/ipc';
import type { P2pSessionSnapshot, P2pSessionStatus } from '../p2p/session';

type ShareTab = 'lan' | 'p2p' | 'torrent';

export interface ShareViewProps {
  lan: LanSnapshot | null;
  language: Language;
  stagedPaths: string[];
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
  language,
  stagedPaths,
  onChangeStagedPaths,
  p2pSender,
  p2pReceiver,
  onStartP2pSend,
  onCancelP2pSend,
  onCancelP2pReceive,
  onError,
}: ShareViewProps) {
  const t = createTranslator(language);
  const [tab, setTab] = useState<ShareTab>('lan');
  const [copiedKey, setCopiedKey] = useState<string | null>(null);

  // Torrent share state
  const [torrentSource, setTorrentSource] = useState<string>('');
  const [creatingTorrent, setCreatingTorrent] = useState(false);
  const [createdTorrent, setCreatedTorrent] = useState<CreatedTorrentShareDto | null>(null);

  useEffect(() => {
    let disposed = false;
    void api.lanSetBrowsing(true).catch((e) => {
      if (!disposed) onError(e);
    });
    return () => {
      disposed = true;
      void api.lanSetBrowsing(false).catch(() => {});
    };
  }, [onError]);

  useEffect(() => {
    if (stagedPaths.length === 1 && !torrentSource) {
      setTorrentSource(stagedPaths[0]);
    }
  }, [stagedPaths, torrentSource]);

  const run = (action: () => Promise<unknown>) => {
    void action().catch(onError);
  };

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

  const handleCreateTorrent = async () => {
    if (!torrentSource) return;
    setCreatingTorrent(true);
    setCreatedTorrent(null);
    try {
      const dto = await api.createTorrentShare(torrentSource);
      setCreatedTorrent(dto);
    } catch (e) {
      onError(e);
    } finally {
      setCreatingTorrent(false);
    }
  };

  return (
    <main className="page">
      <section className="bento-card panel">
        <h2>{t('share')}</h2>

        <div className="share-tabs" role="tablist">
          <button
            type="button"
            role="tab"
            aria-selected={tab === 'lan'}
            className={`seg-btn ${tab === 'lan' ? 'active' : ''}`}
            onClick={() => setTab('lan')}
          >
            <Wifi size={13} style={{ verticalAlign: 'middle', marginRight: 6 }} />
            {t('shareNearbyTab')}
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === 'p2p'}
            className={`seg-btn ${tab === 'p2p' ? 'active' : ''}`}
            onClick={() => setTab('p2p')}
          >
            <Globe size={13} style={{ verticalAlign: 'middle', marginRight: 6 }} />
            {t('shareInternetTab')}
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === 'torrent'}
            className={`seg-btn ${tab === 'torrent' ? 'active' : ''}`}
            onClick={() => setTab('torrent')}
          >
            <Magnet size={13} style={{ verticalAlign: 'middle', marginRight: 6 }} />
            {t('shareTorrentTab')}
          </button>
        </div>

        {/* Tab 1: Nearby (LAN) */}
        {tab === 'lan' && (
          <div>
            <label style={{ display: 'inline-flex', alignItems: 'center', gap: 8, marginBottom: 14 }}>
              <input
                type="checkbox"
                checked={lan?.receivingEnabled ?? false}
                onChange={(e) => run(() => api.lanSetReceiving(e.target.checked))}
              />
              <span>{t('visibleOnLan')}</span>
            </label>

            <div className="toolbar">
              <button onClick={addFiles}>{t('addFiles')}</button>
              <button onClick={addFolder}>{t('addFolder')}</button>
            </div>

            {stagedPaths.map((path) => (
              <div className="settings-row toolbar" key={path}>
                <span className="path" style={{ flex: 1 }}>
                  {path}
                </span>
                <button onClick={() => onChangeStagedPaths((p) => p.filter((x) => x !== path))}>
                  {t('remove')}
                </button>
              </div>
            ))}

            <h3>{t('nearbyDevices')}</h3>
            {lan?.discoveryError && <p className="error-text">{lan.discoveryError}</p>}
            {!lan?.peers.length && <p className="muted">{t('noNearbyDevices')}</p>}
            {lan?.peers.map((peer) => (
              <div className="settings-row toolbar" key={peer.id}>
                <strong>{peer.name}</strong>
                <span className="badge">{peer.os === 'macos' ? 'macOS' : 'Windows'}</span>
                <button
                  className="primary"
                  disabled={!stagedPaths.length}
                  onClick={() => run(() => api.lanSendPaths(peer.id, stagedPaths))}
                >
                  {t('send')}
                </button>
              </div>
            ))}

            <h3>{t('transfers')}</h3>
            {!lan?.transfers.length && <p className="muted">{t('empty')}</p>}
            {lan?.transfers
              .slice()
              .reverse()
              .map((tr) => (
                <div className="settings-row" key={tr.id}>
                  <div className="toolbar">
                    <strong>
                      {tr.direction === 'outgoing' ? t('toDevice') : t('fromDevice')}{' '}
                      {lan.peers.find((p) => p.id === tr.peerId)?.name ?? tr.peerId}
                    </strong>
                    <span className="badge">{tr.status}</span>
                    {!['completed', 'failed', 'cancelled'].includes(tr.status) && (
                      <button onClick={() => run(() => api.lanCancelTransfer(tr.id))}>
                        {t('cancel')}
                      </button>
                    )}
                  </div>
                  <progress max={tr.totalBytes || 1} value={tr.bytesTransferred} />
                  <small className="muted">
                    {formatBytes(tr.bytesTransferred)} / {formatBytes(tr.totalBytes)}
                    {tr.error && ` · ${tr.error}`}
                  </small>
                </div>
              ))}
          </div>
        )}

        {/* Tab 2: Internet Link (P2P) */}
        {tab === 'p2p' && (
          <div>
            <p className="muted" style={{ marginTop: 0 }}>
              {t('p2pShareHint')}
            </p>

            {!senderActive && (
              <>
                <div className="toolbar">
                  <button onClick={addFiles}>{t('addFiles')}</button>
                  <button onClick={addFolder}>{t('addFolder')}</button>
                  <button
                    className="primary"
                    disabled={stagedPaths.length === 0}
                    onClick={() => run(() => onStartP2pSend(stagedPaths))}
                  >
                    <Radio size={14} style={{ verticalAlign: 'middle', marginRight: 6 }} />
                    {t('startSharing')}
                  </button>
                </div>

                {stagedPaths.map((path) => (
                  <div className="settings-row toolbar" key={path}>
                    <span className="path" style={{ flex: 1 }}>
                      {path}
                    </span>
                    <button onClick={() => onChangeStagedPaths((p) => p.filter((x) => x !== path))}>
                      {t('remove')}
                    </button>
                  </div>
                ))}
              </>
            )}

            {p2pSender && p2pSender.status !== 'idle' && (
              <div className="preview-card" style={{ marginTop: 12 }}>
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
              <div className="preview-card" style={{ marginTop: 14 }}>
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
          </div>
        )}

        {/* Tab 3: Torrent Share */}
        {tab === 'torrent' && (
          <div>
            <p className="muted" style={{ marginTop: 0 }}>
              {t('torrentShareHint')}
            </p>

            <div className="toolbar">
              <button
                onClick={() =>
                  run(async () => {
                    const files = await api.lanPickFiles();
                    if (files[0]) setTorrentSource(files[0]);
                  })
                }
              >
                {t('selectSource')}
              </button>
              <button
                onClick={() =>
                  run(async () => {
                    const dir = await api.lanPickFolder();
                    if (dir) setTorrentSource(dir);
                  })
                }
              >
                {t('selectFolderSource')}
              </button>
              <button
                className="primary"
                disabled={!torrentSource || creatingTorrent}
                onClick={() => void handleCreateTorrent()}
              >
                {creatingTorrent ? t('creatingTorrent') : t('createAndSeed')}
              </button>
            </div>

            {torrentSource && (
              <div className="dest-row" style={{ marginBottom: 12 }}>
                <FolderOpen size={15} className="muted" />
                <span className="path" title={torrentSource}>
                  {torrentSource}
                </span>
              </div>
            )}

            {creatingTorrent && <progress aria-label={t('creatingTorrent')} />}

            {createdTorrent && (
              <div className="preview-card">
                <div className="toolbar" style={{ marginBottom: 0 }}>
                  <strong>{createdTorrent.name}</strong>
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
          </div>
        )}
      </section>
    </main>
  );
}
