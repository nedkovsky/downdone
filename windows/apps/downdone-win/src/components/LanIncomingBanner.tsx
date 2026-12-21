import { useState } from 'react';
import { CircleCheck, Folder, Monitor, Smartphone, X } from 'lucide-react';
import { api } from '../api/tauri';
import { createTranslator, fileCountNoun } from '../i18n/translations';
import { formatBytes } from '../utils/format';
import type { LanIncomingRequestInfo, LanReceivedInfo, Language } from '../types/ipc';

export function LanIncomingBanner({
  request,
  language = 'system',
  inline = false,
  defaultDirectory,
  onError,
}: {
  request: LanIncomingRequestInfo;
  language?: Language;
  inline?: boolean;
  defaultDirectory?: string | null;
  onError: (e: unknown) => void;
}) {
  const t = createTranslator(language);
  const o = request.offer;
  const isPhone = o.os === 'mobile';
  const device = o.os === 'macos' ? 'macOS' : 'Windows';
  const [directory, setDirectory] = useState<string | null>(null);
  const Icon = isPhone ? Smartphone : Monitor;
  const accept = (remember = false) => void api.lanAcceptIncoming(request.id, directory, remember).catch(onError);
  const rememberButton = request.canRemember && (
    <button type="button" onClick={() => accept(true)}>
      {t(isPhone ? 'acceptUntilDisconnected' : 'alwaysAccept')}
    </button>
  );
  const decline = () => void api.lanDeclineIncoming(request.id).catch(onError);
  if (inline) {
    const destination = directory ?? defaultDirectory ?? t('downloads');
    return (
      <section className="share-incoming-strip" aria-label={t('incomingShare')}>
        <div className="share-section-heading">
          <div className="share-incoming-sender" role="status">
            <Icon size={18} aria-hidden="true" />
            <strong>{o.senderName}</strong>
            <small>{o.fileCount} {fileCountNoun(language, o.fileCount)} · {formatBytes(o.totalBytes)}</small>
          </div>
          <span className="badge green-badge">LAN</span>
        </div>
        <div className="share-incoming-bottom">
          <div className="share-incoming-destination">
            <strong title={o.shareName}>{o.shareName}</strong>
            <span aria-hidden="true">→</span>
            <Folder size={16} aria-hidden="true" />
            <span title={destination}>{destination}</span>
            <button type="button" className="text-button"
              onClick={() => void api.pickFolder(directory ?? defaultDirectory).then((path) => {
                if (path) setDirectory(path);
              }).catch(onError)}>{t('shareChangeFolder')}</button>
          </div>
          <div className="share-row-actions">
            <button type="button" onClick={decline}>{t('decline')}</button>
            {rememberButton}
            <button type="button" className="primary" onClick={() => accept()}>{t('accept')}</button>
          </div>
        </div>
      </section>
    );
  }
  return (
    <>
      {isPhone && <div className="phone-incoming-scrim" aria-hidden="true" />}
      <div className={isPhone ? 'global-toast phone-incoming' : 'global-toast'} role="dialog" aria-label={t('incomingShare')}>
        <div>
          {isPhone && (
            <h2 className="phone-incoming-heading">
              <Smartphone size={20} aria-hidden="true" />
              {t('incomingShare')}
            </h2>
          )}
          <strong>{o.senderName}</strong>{' '}
          {!isPhone && <span className="badge">{device}</span>}
          <p className="lan-incoming-details">
            {o.shareName} · {o.fileCount} {fileCountNoun(language, o.fileCount)} ·{' '}
            {formatBytes(o.totalBytes)}
          </p>
          <div className="toolbar lan-incoming-actions">
            <button
              className="primary"
              onClick={() => accept()}
            >
              {t('accept')}
            </button>
            <button onClick={decline}>
              {t('decline')}
            </button>
            {rememberButton}
          </div>
        </div>
      </div>
    </>
  );
}

export function LanReceivedBanner({
  received, language, onError,
}: {
  received: LanReceivedInfo;
  language: Language;
  onError: (e: unknown) => void;
}) {
  const t = createTranslator(language);
  const name = received.path.split(/[\\/]/).at(-1) || received.path;

  return (
    <section className="share-incoming-strip" aria-label={t('receivedFrom', { device: received.peerName })}>
      <div className="share-incoming-bottom">
        <div className="share-received-file">
          <CircleCheck size={18} aria-hidden="true" />
          <div role="status">
            <strong>{t('receivedFrom', { device: received.peerName })}</strong>
            <small title={received.path}>{name}</small>
          </div>
        </div>
        <div className="share-row-actions">
          <button type="button" className="primary" onClick={() => void api.revealInExplorer(received.path).catch(onError)}>
            {t('openReceivedFolder')}
          </button>
          <button type="button" aria-label={t('close')} onClick={() => void api.lanDismissLastReceived(received.id).catch(onError)}>
            <X size={15} aria-hidden="true" />
          </button>
        </div>
      </div>
    </section>
  );
}
