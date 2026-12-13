import { useState } from 'react';
import { api } from '../api/tauri';
import { resolveLanguage } from '../i18n/translations';
import type { CloudProvider, Language } from '../types/ipc';
import { errorMessage } from './RenameAccountModal';

const permissions: Record<CloudProvider, string> = {
  'google-drive': 'https://myaccount.google.com/connections',
  dropbox: 'https://www.dropbox.com/account/connected_apps',
  onedrive: 'https://account.live.com/consent/Manage',
};

export function PrivacyNotice({ language = 'system', provider }: { language?: Language; provider?: CloudProvider }) {
  const ru = resolveLanguage(language) === 'ru';
  const text = (en: string, russian: string) => ru ? russian : en;
  const [error, setError] = useState('');
  const link = (label: string, url: string) => <button type="button" onClick={() => {
    setError('');
    void api.openUrl(url).catch(e => setError(errorMessage(e)));
  }}>{label}</button>;

  return <section className="privacy-notice">
    {provider ? <>
      <p>{text('Browse, download, and upload cloud files on this device. Files and credentials go to the provider, not to DownDone’s server.', 'Просмотр, скачивание и загрузка облачных файлов выполняются на этом устройстве. Файлы и учётные данные передаются провайдеру, а не серверу DownDone.')}</p>
      {provider !== 'google-drive' && <p>{text('Authorization uses rclone’s OAuth client. Review the requested permissions on the provider’s website.', 'Для авторизации используется OAuth-клиент rclone. Проверьте запрашиваемые разрешения на сайте провайдера.')}</p>}
      {provider === 'google-drive' && <>
        <p>{text('Use your own Desktop OAuth client. Google’s Personal mode is limited to the project creator; public clients may require verification. Publishing a project does not replace verification.', 'Используйте собственный OAuth-клиент типа Desktop. Режим Personal у Google доступен только создателю проекта; публичным клиентам может требоваться проверка. Публикация проекта не заменяет проверку.')}</p>
        <div className="toolbar">
          {link(text('Client ID setup guide', 'Настройка Client ID'), 'https://rclone.org/drive/#making-your-own-client-id')}
          {link(text('Google verification rules', 'Правила проверки Google'), 'https://support.google.com/cloud/answer/13464323')}
        </div>
      </>}
    </> : <>
      <h3>{text('Privacy', 'Конфиденциальность')}</h3>
      <p>{text('Independent application. No affiliation with the storage providers.', 'Независимое приложение. Не связано с поставщиками хранилищ.')}</p>
      <p>{text('Removing a connection does not revoke access at the provider. Manage permissions on the provider’s website.', 'Удаление подключения не отзывает доступ у провайдера. Управляйте разрешениями на его сайте.')}</p>
    </>}
    <div className="toolbar">
      {link(text('Privacy Policy', 'Политика конфиденциальности'), 'https://dd.denbych.com/privacy')}
      {!provider && link(text('Third-party notices', 'Уведомления о сторонних сервисах'), 'https://dd.denbych.com/trademarks')}
      {provider ? link(text('Manage cloud permissions', 'Разрешения облачных хранилищ'), permissions[provider]) : <>
        {link('Google Drive', permissions['google-drive'])}
        {link('Dropbox', permissions.dropbox)}
        {link('OneDrive', permissions.onedrive)}
      </>}
      {(!provider || provider === 'onedrive') && link('Microsoft 365', 'https://myapps.microsoft.com/')}
    </div>
    {error && <p className="error-text" role="alert">{error}</p>}
  </section>;
}
