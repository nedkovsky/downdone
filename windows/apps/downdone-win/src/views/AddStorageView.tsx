import { ProviderIcon } from '../components/ProviderIcon';
import { isComponentUsable } from '../types/ipc';
import type { CloudProvider, ComponentStatusDto, Language } from '../types/ipc';
import { createTranslator, resolveLanguage } from '../i18n/translations';

export function AddStorageView({
  components,
  language,
  onConnect,
  onConnectICloud,
  connectingICloud,
}: {
  components: ComponentStatusDto[];
  language: Language;
  onConnect: (provider: CloudProvider | 'yandex') => void;
  onConnectICloud: () => void;
  connectingICloud: boolean;
}) {
  const t = createTranslator(language);
  const ru = resolveLanguage(language) === 'ru';
  const ready = components.some((c) => c.id === 'rclone' && isComponentUsable(c));
  const providers: [CloudProvider | 'yandex', string, string][] = [
    ['google-drive', 'Google Drive', ru ? 'Требуется Client ID' : 'Client ID required'],
    ['dropbox', 'Dropbox', ru ? 'Авторизация в браузере' : 'Browser OAuth'],
    ['onedrive', 'OneDrive', ru ? 'Авторизация в браузере' : 'Browser OAuth'],
    ['yandex', 'Yandex Disk', ru ? 'OAuth-токен' : 'OAuth token'],
  ];

  return (
    <main className="page">
      <section className="bento-card panel">
        <h2>{t('connectStorage')}</h2>
        {!ready && (
          <p className="notice">
            {ru
              ? 'Компонент rclone не готов. Проверьте настройки.'
              : 'The rclone component is not ready. Check Settings.'}
          </p>
        )}
        <div className="provider-grid">
          <div className="provider-card">
            <ProviderIcon provider="icloud-drive" size={26} />
            <h3>iCloud Drive</h3>
            <small className="badge">{t('folder')}</small>
            <button className="primary" disabled={connectingICloud} onClick={onConnectICloud}>
              {t('selectFolderSource')}
            </button>
          </div>
          {providers.map(([id, name, badge]) => (
            <div className="provider-card" key={id}>
              <ProviderIcon provider={id} size={26} />
              <h3>{name}</h3>
              <small className="badge">{badge}</small>
              <button className="primary" disabled={!ready} onClick={() => onConnect(id)}>
                {ru ? 'Подключить' : 'Connect'}
              </button>
            </div>
          ))}
        </div>
      </section>
    </main>
  );
}
