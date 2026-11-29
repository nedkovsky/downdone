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
  return <section className="app-updates">
    <div className="toolbar"><h3>{text('Updates', 'Обновления')}</h3><span className="badge">{state.currentVersion ? `v${state.currentVersion}` : 'DownDone'}</span><button disabled={busy} onClick={check}>{text('Check for updates', 'Проверить обновления')}</button></div>
    <label><input type="checkbox" checked={settings.automaticallyCheckForUpdates} onChange={event => onAutomaticChange(event.target.checked)}/>{text('Check automatically', 'Проверять автоматически')}</label>
    <p className="muted">{text('Updates come from GitHub and require your approval to install and restart.', 'Обновления загружаются с GitHub. Установка и перезапуск — только по вашему нажатию.')}</p>
    <p role="status" aria-live="polite">{status}</p>
    {state.phase === 'downloading' && <progress aria-label={text('Update download', 'Загрузка обновления')} {...(state.total ? { value: state.downloaded, max: state.total } : {})}/>}
    {state.notes && <details><summary>{text('What’s new', 'Что нового')}</summary><p className="update-notes">{state.notes}</p></details>}
    {state.error && <p className="warning-text" role="alert">{errors[state.error]}</p>}
    {state.availableVersion && <button className="primary" disabled={busy} onClick={install}>{text('Update and restart', 'Обновить и перезапустить')}</button>}
  </section>;
}
