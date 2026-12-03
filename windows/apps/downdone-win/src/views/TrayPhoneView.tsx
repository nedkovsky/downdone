import { useEffect, useState } from 'react';
import { listen } from '@tauri-apps/api/event';
import { api } from '../api/tauri';
import { LanIncomingBanner, LanReceivedBanner } from '../components/LanIncomingBanner';
import { usePhonePairingCode } from '../components/PhonePairingCode';
import { errorMessage } from '../components/RenameAccountModal';
import { createTranslator } from '../i18n/translations';
import { DEFAULT_SETTINGS, type LanMobileSnapshot, type LanSnapshot } from '../types/ipc';

export function TrayPhoneView() {
  const [settings, setSettings] = useState(DEFAULT_SETTINGS);
  const [mobile, setMobile] = useState<LanMobileSnapshot | null>(null);
  const [lan, setLan] = useState<LanSnapshot | null>(null);
  const [error, setError] = useState('');
  const qr = usePhonePairingCode(mobile?.qrUrl);
  const t = createTranslator(settings.language);

  useEffect(() => {
    let disposed = false;
    let mobileEventReceived = false;
    let lanEventReceived = false;
    const cleanups: Array<() => void> = [];
    const subscribe = async (pending: Promise<() => void>) => {
      const unlisten = await pending;
      if (disposed) unlisten();
      else cleanups.push(unlisten);
    };
    const reloadSettings = () => {
      void api.getSettings().then((current) => {
        if (disposed) return;
        setSettings(current);
        const systemDark = window.matchMedia('(prefers-color-scheme: dark)').matches;
        const theme = current.themePreference ?? 'system';
        document.documentElement.dataset.theme = theme === 'system' ? (systemDark ? 'dark' : 'light') : theme;
      }).catch((e) => { if (!disposed) setError(errorMessage(e)); });
    };
    reloadSettings();
    void Promise.all([
      subscribe(api.onLanMobileEvent((snapshot) => {
        mobileEventReceived = true;
        if (!disposed) setMobile(snapshot);
      })),
      subscribe(api.onLanEvent((snapshot) => {
        lanEventReceived = true;
        if (!disposed) setLan(snapshot);
      })),
      subscribe(listen('phone-qr:shown', () => {
        if (disposed) return;
        setError('');
        reloadSettings();
      })),
    ]).then(async () => {
      const [phone, sharing] = await Promise.all([api.lanMobileGetState(), api.lanGetState()]);
      if (disposed) return;
      if (!mobileEventReceived) setMobile(phone);
      if (!lanEventReceived) setLan(sharing);
    }).catch((e) => { if (!disposed) setError(errorMessage(e)); });
    return () => {
      disposed = true;
      cleanups.forEach((unlisten) => unlisten());
    };
  }, []);

  const onError = (cause: unknown) => setError(errorMessage(cause));
  const incoming = lan?.incoming.find((request) => request.offer.os === 'mobile');
  const received = lan?.lastReceived;
  const mobileReceipt = received && lan?.transfers.some((transfer) =>
    transfer.id === received.id && transfer.peerId === 'mobile');

  return (
    <main className="tray-phone-panel">
      {qr ? (
        <div className="mobile-share-pairing">
          <img src={qr} alt={t('connectPhoneQr')} />
          <div><p className="muted">{t('scanPhoneQr')}</p></div>
        </div>
      ) : mobile?.peerName ? (
        <div className="share-section-heading">
          <strong>{mobile.peerName}</strong>
          <button type="button" onClick={() => void api.lanMobileStop().catch(onError)}>
            {t('disconnectPhone')}
          </button>
        </div>
      ) : (
        <button type="button" className="primary"
          onClick={() => void api.lanMobileStart().catch(onError)}>{t('connectPhoneQr')}</button>
      )}
      {incoming ? (
        <LanIncomingBanner key={incoming.id} request={incoming} language={settings.language}
          inline defaultDirectory={settings.defaultDownloadDir} onError={onError} />
      ) : mobileReceipt && (
        <LanReceivedBanner received={received} language={settings.language} onError={onError} />
      )}
      {(error || mobile?.error) && <p className="error-text" role="alert">{error || mobile?.error}</p>}
    </main>
  );
}
