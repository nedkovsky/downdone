import { useState } from 'react';
import { Waypoints } from 'lucide-react';
import { createTranslator, resolveLanguage } from '../i18n/translations';
import type { AppSettings, TorrentAssociationStatusDto, TorrentSettings } from '../types/ipc';

function TorrentNumber({ label, value, min = 0, max = Number.MAX_SAFE_INTEGER, step = 1, unit, onSave }: {
  label: string;
  value: number;
  min?: number;
  max?: number;
  step?: number | 'any';
  unit?: string;
  onSave: (value: number) => void;
}) {
  const [draft, setDraft] = useState<string | null>(null);

  return (
    <label className="torrent-field">
      <span>{label}</span>
      <span className="torrent-input">
        <input
          type="number"
          min={min}
          max={max}
          step={step}
          value={draft ?? value}
          onChange={(event) => setDraft(event.currentTarget.value)}
          onBlur={(event) => {
            const { validity, valueAsNumber, value: input } = event.currentTarget;
            setDraft(null);
            if (validity.badInput || validity.stepMismatch) return;
            const next = input === '' ? min : Math.min(max, Math.max(min, valueAsNumber));
            if (next !== value) onSave(next);
          }}
          onKeyDown={(event) => {
            if (event.key === 'Enter') event.currentTarget.blur();
          }}
        />
        {unit && <span>{unit}</span>}
      </span>
    </label>
  );
}

export function TorrentSettingsSection({
  settings, language, onChange, clearingCache, onClearCache, association, registering, onRegister,
}: {
  settings: TorrentSettings;
  language: AppSettings['language'];
  onChange: (patch: Partial<TorrentSettings>) => void;
  clearingCache: boolean;
  onClearCache: () => void;
  association: TorrentAssociationStatusDto | null;
  registering: boolean;
  onRegister: () => void;
}) {
  const t = createTranslator(language);
  const locale = resolveLanguage(language);
  const text = (en: string, ru: string) => locale === 'ru' ? ru : en;
  const shortLabels = locale === 'en' || locale === 'ru';
  const speedUnit = shortLabels ? text('KB/s', 'КБ/с') : undefined;
  const [listenDraft, setListenDraft] = useState<string | null>(null);
  const [dhtDraft, setDhtDraft] = useState<string | null>(null);
  // The torrent engine ignores ports below 1024 and uses its automatic port instead.
  const savedListenPort = settings.listenPort >= 1024 ? settings.listenPort : 0;
  const savedDhtPort = settings.dhtListenPort >= 1024 ? settings.dhtListenPort : 0;
  const listenPort = listenDraft ?? (savedListenPort || '');
  const dhtPort = dhtDraft ?? (savedDhtPort || '');
  const portsChanged = Number(listenPort) !== savedListenPort || Number(dhtPort) !== savedDhtPort;

  return (
    <section className="settings-card torrent-settings" aria-labelledby="torrent-heading">
      <h3 id="torrent-heading"><Waypoints size={18} aria-hidden="true" />{t('bitTorrentSection')}</h3>
      <p className="settings-help">
        {text('Speed limits apply to new downloads. Enter 0 for unlimited speed.', 'Лимиты скорости применяются к новым загрузкам. Введите 0, чтобы снять ограничение.')}
      </p>
      <div className="torrent-grid">
        <TorrentNumber
          label={shortLabels ? text('Download speed', 'Скорость загрузки') : t('maxDownloadLimit')}
          unit={speedUnit}
          value={settings.maxDownloadLimitKbps}
          onSave={(value) => onChange({ maxDownloadLimitKbps: value })}
        />
        <TorrentNumber
          label={shortLabels ? text('Upload speed', 'Скорость отдачи') : t('maxUploadLimit')}
          unit={speedUnit}
          value={settings.maxUploadLimitKbps}
          onSave={(value) => onChange({ maxUploadLimitKbps: value })}
        />
        <TorrentNumber
          label={t('maxConcurrentTorrents')}
          value={settings.maxConcurrentTorrents}
          min={1}
          max={8}
          onSave={(value) => onChange({ maxConcurrentTorrents: value })}
        />
      </div>

      <div className="settings-group">
        <label className="settings-toggle">
          <input type="checkbox" checked={settings.seedAfterDownload} onChange={(e) => onChange({ seedAfterDownload: e.target.checked })} />
          <span>{t('seedAfterDownload')}</span>
        </label>
        {settings.seedAfterDownload && (
          <div className="torrent-grid torrent-grid-pair">
            <TorrentNumber label={t('seedRatioLimit')} value={settings.seedRatioLimit} max={100} step="any" onSave={(value) => onChange({ seedRatioLimit: value })} />
            <TorrentNumber label={t('seedTimeMinutes')} value={settings.seedTimeMinutes} max={4_294_967_295} onSave={(value) => onChange({ seedTimeMinutes: value })} />
          </div>
        )}
      </div>

      <div className="settings-group">
        <h4>{text('Network & Privacy', 'Сеть и конфиденциальность')}</h4>
        <label className="settings-toggle">
          <input type="checkbox" checked={settings.enableIpv6Dht} onChange={(e) => onChange({ enableIpv6Dht: e.target.checked })} />
          <span>{t('enableIpv6Dht')}</span>
        </label>
        <label className="settings-toggle">
          <input type="checkbox" checked={settings.requireEncryption} onChange={(e) => onChange({ requireEncryption: e.target.checked })} />
          <span>{t('requireEncryption')}</span>
        </label>
        <label className="settings-toggle">
          <input type="checkbox" checked={settings.anonymousMode} onChange={(e) => onChange({ anonymousMode: e.target.checked })} />
          <span>{t('anonymousMode')}</span>
        </label>
        <label className="settings-toggle">
          <input type="checkbox" checked={settings.trackersOnly} onChange={(e) => onChange({ trackersOnly: e.target.checked })} />
          <span>{t('trackersOnly')}</span>
        </label>
        <form className="torrent-grid torrent-ports" onSubmit={(event) => {
          event.preventDefault();
          if (!portsChanged) return;
          onChange({ listenPort: Number(listenPort), dhtListenPort: Number(dhtPort) });
          setListenDraft(null);
          setDhtDraft(null);
        }}>
          <label className="torrent-field">
            <span>{shortLabels ? text('Incoming TCP port', 'Входящий TCP-порт') : t('listenPort')}</span>
            <input type="number" min={Number(listenPort) === 0 ? 0 : 1024} max={65535} value={listenPort} placeholder={shortLabels ? text('Auto', 'Авто') : '0'} onChange={(e) => setListenDraft(e.target.value)} />
          </label>
          <label className="torrent-field">
            <span>{shortLabels ? text('DHT UDP port', 'UDP-порт DHT') : t('dhtListenPort')}</span>
            <input type="number" min={Number(dhtPort) === 0 ? 0 : 1024} max={65535} value={dhtPort} placeholder={shortLabels ? text('Auto', 'Авто') : '0'} onChange={(e) => setDhtDraft(e.target.value)} />
          </label>
          <button type="submit" disabled={!portsChanged}>{shortLabels ? text('Apply', 'Применить') : t('save')}</button>
        </form>
        <small>{t('torrentPrivacyHint')}</small>
      </div>

      <div className="settings-group settings-item">
        <h4>{text('Torrent metadata cache', 'Кэш метаданных торрентов')}</h4>
        <button disabled={clearingCache} onClick={onClearCache}>{t('clearTorrentCache')}</button>
      </div>
      {association?.supported && (
        <div className="settings-group settings-item">
          <div className="settings-field-copy">
            <h4>{t('torrentAssocDefaultLabel')}</h4>
            <span className={association.isDefault ? 'success-text' : 'muted'}>
              {association.isDefault ? t('torrentAssocIsDefault') : t('torrentAssocNotDefault')}
            </span>
          </div>
          <button disabled={registering} onClick={onRegister}>{t('torrentAssocSetDefault')}</button>
        </div>
      )}
    </section>
  );
}
