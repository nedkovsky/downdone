import { RefreshCw } from 'lucide-react';
import { resolveLanguage } from '../i18n/translations';
import type { AppSettings } from '../types/ipc';
import type { AppUpdater } from './useAppUpdater';

export function AppUpdatesSection({ updater, settings, onAutomaticChange }: { updater: AppUpdater; settings: AppSettings; onAutomaticChange: (enabled: boolean) => void }) {
  const { state, check, install } = updater;
  const text = (en: string, ru: string) => resolveLanguage(settings.language) === 'ru' ? ru : en;
  const busy = ['checking', 'downloading', 'installing'].includes(state.phase);
  const status = state.phase === 'checking' ? text('Checking for updates…', 'Проверяем обновления…')
    : state.phase === 'current' ? text('You’re up to date.', 'У вас последняя версия.')
    : state.phase === 'downloading' ? text('Downloading and verifying update…', 'Скачиваем и проверяем обновление…')
    : state.phase === 'installing' ? text('Installing update. DownDone will restart…', 'Устанавливаем обновление. DownDone перезапустится…')
    : state.availableVersion ? text(`Version ${state.availableVersion} is available.`, `Доступна версия ${state.availableVersion}.`) : '';
  const errors = {
    check: text('Couldn’t check for updates. Please try again.', 'Не удалось проверить обновления. Попробуйте ещё раз.'),
    download: text('Couldn’t download or verify the update. Nothing was installed. Please try again.', 'Не удалось скачать или проверить обновление. Ничего не установлено. Попробуйте ещё раз.'),
    install: text('Couldn’t start the update. Please try again.', 'Не удалось запустить обновление. Попробуйте ещё раз.'),
    busy: text('Pause downloads and finish local transfers and component installation before updating.', 'Приостановите загрузки и завершите локальные передачи и установку компонентов перед обновлением.'),
  };
  return <section className="settings-card app-updates" aria-labelledby="updates-heading">
    <div className="settings-card-header">
      <div>
        <h3 id="updates-heading"><RefreshCw size={18} aria-hidden="true" />{text('Updates', 'Обновления')}</h3>
        {state.currentVersion && <p className="settings-updates-subtitle">{text('Current version:', 'Текущая версия:')} {state.currentVersion}</p>}
      </div>
      <div className="settings-actions">
        <label className="settings-toggle settings-update-automatic"><input type="checkbox" checked={settings.automaticallyCheckForUpdates} onChange={event => onAutomaticChange(event.target.checked)}/><span>{text('Check automatically', 'Проверять автоматически')}</span></label>
        <button disabled={busy} onClick={check}>{state.phase === 'checking' ? text('Checking…', 'Проверяем…') : text('Check', 'Проверить')}</button>
      </div>
    </div>
    <div className={state.availableVersion ? 'settings-item settings-update-offer' : 'settings-update-status'}>
      <span role="status" aria-live="polite">{status}</span>
      {state.availableVersion && (
        <button className="primary" disabled={busy} onClick={install}>
          {text('Update and restart', 'Обновить и перезапустить')}
        </button>
      )}
    </div>
    {state.phase === 'downloading' && <progress aria-label={text('Update download', 'Загрузка обновления')} {...(state.total ? { value: state.downloaded, max: state.total } : {})}/>}
    {state.notes && <details className="settings-update-notes"><summary>{text('What’s new', 'Что нового')}</summary><p className="update-notes">{state.notes}</p></details>}
    {state.error && <p className="warning-text" role="alert">{errors[state.error]}</p>}
  </section>;
}
