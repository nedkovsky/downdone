import { useEffect, useState } from 'react';
import { AppUpdatesSection } from '../updates/AppUpdatesSection';
import type { AppUpdater } from '../updates/useAppUpdater';
import { AppFooter } from '../components/AppFooter';
import { ProviderIcon } from '../components/ProviderIcon';
import { PrivacyNotice } from '../components/PrivacyNotice';
import { api } from '../api/tauri';
import { SUPPORTED_LANGUAGES, createTranslator, resolveLanguage } from '../i18n/translations';
import { formatBytes } from '../utils/format';
import { isComponentUsable } from '../types/ipc';
import type {
  AccountDto,
  AppSettings,
  CloudProvider,
  ComponentDownloadProgressDto,
  ComponentStatusDto,
  LanSnapshot,
  TorrentAssociationStatusDto,
  TorrentSettings,
  YtdlpUpdateInfoDto,
} from '../types/ipc';

const MEDIA_COOKIE_FAMILIES: ReadonlyArray<{ id: string; label: string }> = [
  { id: 'youtube', label: 'YouTube' },
  { id: 'instagram', label: 'Instagram' },
  { id: 'tiktok', label: 'TikTok' },
  { id: 'x', label: 'X / Twitter' },
  { id: 'facebook', label: 'Facebook' },
  { id: 'vimeo', label: 'Vimeo' },
  { id: 'vk', label: 'VK' },
];

export function SettingsView({
  updater,
  lan,
  onLanError,
  settings,
  accounts,
  components,
  componentProgress,
  componentDownloading,
  downloadComponents,
  update,
  onSyncSettings,
  run,
  onToast,
  onAdd,
  onRename,
  onDelete,
  onReconnect,
}: {
  updater: AppUpdater;
  lan: LanSnapshot | null;
  onLanError: (e: unknown) => void;
  settings: AppSettings;
  accounts: AccountDto[];
  components: ComponentStatusDto[];
  componentProgress: Record<string, ComponentDownloadProgressDto>;
  componentDownloading: boolean;
  downloadComponents: (action: () => Promise<unknown>) => Promise<void>;
  update: (s: AppSettings) => Promise<void>;
  onSyncSettings: (s: AppSettings) => void;
  run: (a: () => Promise<unknown>) => void;
  onToast: (message: string) => void;
  onAdd: () => void;
  onRename: (a: AccountDto) => void;
  onDelete: (a: AccountDto) => void;
  onReconnect: (a: AccountDto, p: CloudProvider) => void;
}) {
  const t = createTranslator(settings.language);
  const ru = resolveLanguage(settings.language) === 'ru';
  const text = (en: string, r: string) => (ru ? r : en);
  const parentDir = (p: string | null) => (p ? p.replace(/[\\/][^\\/]+$/, '') || null : null);

  const [deviceNameInput, setDeviceNameInput] = useState(
    settings.lanDeviceName ?? lan?.deviceName ?? '',
  );
  const [savingDeviceName, setSavingDeviceName] = useState(false);
  const [cookieFamilies, setCookieFamilies] = useState<string[]>([]);
  const [clearingCache, setClearingCache] = useState(false);
  const [torrentAssoc, setTorrentAssoc] = useState<TorrentAssociationStatusDto | null>(null);
  const [registeringAssoc, setRegisteringAssoc] = useState(false);
  const [checkingYtdlp, setCheckingYtdlp] = useState(false);
  const [ytdlpUpdateInfo, setYtdlpUpdateInfo] = useState<YtdlpUpdateInfoDto | null>(null);

  useEffect(() => {
    setDeviceNameInput(settings.lanDeviceName ?? lan?.deviceName ?? '');
  }, [settings.lanDeviceName, lan?.deviceName]);

  useEffect(() => {
    let active = true;
    void api
      .listMediaCookieFamilies()
      .then((list) => {
        if (active) setCookieFamilies(list);
      })
      .catch(() => {});
    void api
      .getTorrentAssociationStatus()
      .then((status) => {
        if (active) setTorrentAssoc(status);
      })
      .catch(() => {});
    return () => {
      active = false;
    };
  }, []);

  const patch = (p: Partial<AppSettings>) => {
    void update({ ...settings, ...p });
  };

  const patchTorrent = (p: Partial<TorrentSettings>) => {
    void update({
      ...settings,
      torrentSettings: { ...settings.torrentSettings, ...p },
    });
  };

  const handleSaveDeviceName = async () => {
    setSavingDeviceName(true);
    try {
      const trimmed = deviceNameInput.trim();
      await api.lanSetDeviceName(trimmed);
      const refreshed = await api.getSettings();
      onSyncSettings(refreshed);
      onToast(t('deviceNameSaved'));
    } catch (e) {
      onLanError(e);
    } finally {
      setSavingDeviceName(false);
    }
  };

  const handleClearTorrentCache = async () => {
    setClearingCache(true);
    try {
      const freed = await api.clearTorrentMetadataCache();
      onToast(`${t('cacheCleared')} (${formatBytes(freed)})`);
    } catch (e) {
      onLanError(e);
    } finally {
      setClearingCache(false);
    }
  };

  const handleImportCookies = async (family: string) => {
    try {
      const path = await api.pickCookiesFile();
      if (!path) return;
      await api.importMediaCookies(family, path);
      const updated = await api.listMediaCookieFamilies();
      setCookieFamilies(updated);
      onToast(`${family}: ${t('cookiesImported')}`);
    } catch (e) {
      onLanError(e);
    }
  };

  const handleDeleteCookies = async (family: string) => {
    try {
      await api.deleteMediaCookies(family);
      const updated = await api.listMediaCookieFamilies();
      setCookieFamilies(updated);
    } catch (e) {
      onLanError(e);
    }
  };

  const handleRegisterTorrentAssoc = async () => {
    setRegisteringAssoc(true);
    try {
      const updated = await api.registerTorrentAssociation();
      setTorrentAssoc(updated);
      onToast(
        updated.isDefault ? t('torrentAssocIsDefault') : t('torrentAssocRegisteredHint'),
      );
    } catch (e) {
      onLanError(e);
    } finally {
      setRegisteringAssoc(false);
    }
  };

  const handleCheckYtdlpUpdate = async () => {
    setCheckingYtdlp(true);
    try {
      const info = await api.checkYtdlpUpdate();
      setYtdlpUpdateInfo(info);
      if (!info.updateAvailable) {
        onToast(
          t('ytdlpUpToDate', {
            version: info.installedVersion || info.latestVersion,
          }),
        );
      }
    } catch (e) {
      onLanError(e);
    } finally {
      setCheckingYtdlp(false);
    }
  };

  const handleInstallYtdlpUpdate = async () => {
    await downloadComponents(() => api.downloadComponent('yt-dlp'));
    setYtdlpUpdateInfo(null);
  };

  const ts = settings.torrentSettings;

  return (
    <main className="page">
      <section className="bento-card panel settings-panel">
        <h2>{t('settings')}</h2>

        <section>
          <h3>{text('Appearance & Language', 'Внешний вид и язык')}</h3>
          <label>
            {text('Theme', 'Тема')}{' '}
            <select
              value={settings.themePreference}
              onChange={(e) =>
                patch({ themePreference: e.target.value as AppSettings['themePreference'] })
              }
            >
              <option value="system">{text('System', 'Системная')}</option>
              <option value="light">{text('Light', 'Светлая')}</option>
              <option value="dark">{text('Dark', 'Тёмная')}</option>
            </select>
          </label>
          <label>
            {text('Language', 'Язык')}{' '}
            <select
              value={settings.language}
              onChange={(e) => patch({ language: e.target.value as AppSettings['language'] })}
            >
              <option value="system">{t('systemLanguage')}</option>
              {SUPPORTED_LANGUAGES.map((lang) => (
                <option key={lang.code} value={lang.code}>
                  {lang.nativeName}
                </option>
              ))}
            </select>
          </label>
        </section>

        <AppUpdatesSection
          updater={updater}
          settings={settings}
          onAutomaticChange={(enabled) => patch({ automaticallyCheckForUpdates: enabled })}
        />

        <section>
          <h3>{text('Downloads', 'Загрузки')}</h3>
          <label>
            {text('Default download folder', 'Папка загрузок')}{' '}
            <span className="path">{settings.defaultDownloadDir || text('Default', 'По умолчанию')}</span>{' '}
            <button
              onClick={() =>
                run(async () => {
                  const p = await api.pickFolder(settings.defaultDownloadDir);
                  if (p) await update({ ...settings, defaultDownloadDir: p });
                })
              }
            >
              {text('Choose…', 'Выбрать…')}
            </button>{' '}
            <button onClick={() => patch({ defaultDownloadDir: null })}>
              {text('Reset', 'Сбросить')}
            </button>
          </label>
          <label>
            {text('Max concurrent downloads', 'Одновременные загрузки')}{' '}
            <input
              type="number"
              min="1"
              max="8"
              value={settings.maxConcurrentDownloads}
              onChange={(e) =>
                patch({
                  maxConcurrentDownloads: Math.max(1, Math.min(8, Number(e.target.value) || 1)),
                })
              }
            />
          </label>
          <label>
            {text('Overwrite conflicts', 'При совпадении файлов')}{' '}
            <select
              value={settings.overwriteBehavior}
              onChange={(e) =>
                patch({ overwriteBehavior: e.target.value as AppSettings['overwriteBehavior'] })
              }
            >
              <option value="ask">{text('Ask', 'Спрашивать')}</option>
              <option value="skip">{t('skip')}</option>
              <option value="replace">{t('replace')}</option>
            </select>
          </label>
          <label>
            {t('closeBehaviorLabel')}{' '}
            <select
              value={settings.closeBehavior}
              onChange={(e) =>
                patch({ closeBehavior: e.target.value as AppSettings['closeBehavior'] })
              }
            >
              <option value="ask">{t('closeBehaviorAsk')}</option>
              <option value="minimizeToTray">{t('closeBehaviorMinimize')}</option>
              <option value="quit">{t('closeBehaviorQuit')}</option>
            </select>
          </label>
          <label>
            <input
              type="checkbox"
              checked={settings.preventSleep}
              onChange={(e) => patch({ preventSleep: e.target.checked })}
            />{' '}
            {text('Prevent sleep during downloads', 'Не переходить в сон при загрузках')}
          </label>
        </section>

        {/* Local Network section (no redundant updateSettings on toggle; editable device name) */}
        <section>
          <h3>{text('Local Network', 'Локальная сеть')}</h3>
          <label>
            <input
              type="checkbox"
              checked={lan?.receivingEnabled ?? false}
              onChange={(e) => {
                const enabled = e.target.checked;
                void api
                  .lanSetReceiving(enabled)
                  .then(() => api.getSettings())
                  .then(onSyncSettings)
                  .catch(onLanError);
              }}
            />{' '}
            {text('Receive files on local network', 'Принимать файлы в локальной сети')}
          </label>
          <div className="settings-inline" style={{ marginTop: 10 }}>
            <span>{t('deviceName')}:</span>
            <input
              type="text"
              value={deviceNameInput}
              placeholder={t('deviceNamePlaceholder')}
              onChange={(e) => setDeviceNameInput(e.target.value)}
            />
            <button
              className="primary"
              disabled={savingDeviceName}
              onClick={() => void handleSaveDeviceName()}
            >
              {t('save')}
            </button>
          </div>
        </section>

        {/* BitTorrent section */}
        <section>
          <div className="toolbar">
            <h3>{t('bitTorrentSection')}</h3>
            <button disabled={clearingCache} onClick={() => void handleClearTorrentCache()}>
              {t('clearTorrentCache')}
            </button>
          </div>
          <div className="settings-grid">
            <label>
              {t('maxConcurrentTorrents')}{' '}
              <input
                type="number"
                min={1}
                max={8}
                value={ts.maxConcurrentTorrents}
                onChange={(e) =>
                  patchTorrent({
                    maxConcurrentTorrents: Math.max(1, Math.min(8, Number(e.target.value) || 1)),
                  })
                }
              />
            </label>
            <label>
              {t('maxDownloadLimit')}{' '}
              <input
                type="number"
                min={0}
                value={ts.maxDownloadLimitKbps}
                onChange={(e) =>
                  patchTorrent({ maxDownloadLimitKbps: Math.max(0, Number(e.target.value) || 0) })
                }
              />
            </label>
            <label>
              {t('maxUploadLimit')}{' '}
              <input
                type="number"
                min={0}
                value={ts.maxUploadLimitKbps}
                onChange={(e) =>
                  patchTorrent({ maxUploadLimitKbps: Math.max(0, Number(e.target.value) || 0) })
                }
              />
            </label>
            <label>
              {t('listenPort')}{' '}
              <input
                type="number"
                min={0}
                max={65535}
                value={ts.listenPort}
                onChange={(e) =>
                  patchTorrent({
                    listenPort: Math.max(0, Math.min(65535, Number(e.target.value) || 0)),
                  })
                }
              />
            </label>
            <label>
              {t('dhtListenPort')}{' '}
              <input
                type="number"
                min={0}
                max={65535}
                value={ts.dhtListenPort}
                onChange={(e) =>
                  patchTorrent({
                    dhtListenPort: Math.max(0, Math.min(65535, Number(e.target.value) || 0)),
                  })
                }
              />
            </label>
          </div>

          <label>
            <input
              type="checkbox"
              checked={ts.seedAfterDownload}
              onChange={(e) => patchTorrent({ seedAfterDownload: e.target.checked })}
            />{' '}
            {t('seedAfterDownload')}
          </label>

          {ts.seedAfterDownload && (
            <div className="settings-grid">
              <label>
                {t('seedRatioLimit')}{' '}
                <input
                  type="number"
                  min={0}
                  max={100}
                  step={0.1}
                  value={ts.seedRatioLimit}
                  onChange={(e) =>
                    patchTorrent({
                      seedRatioLimit: Math.max(0, Math.min(100, Number(e.target.value) || 0)),
                    })
                  }
                />
              </label>
              <label>
                {t('seedTimeMinutes')}{' '}
                <input
                  type="number"
                  min={0}
                  value={ts.seedTimeMinutes}
                  onChange={(e) =>
                    patchTorrent({ seedTimeMinutes: Math.max(0, Number(e.target.value) || 0) })
                  }
                />
              </label>
            </div>
          )}

          <label>
            <input
              type="checkbox"
              checked={ts.requireEncryption}
              onChange={(e) => patchTorrent({ requireEncryption: e.target.checked })}
            />{' '}
            {t('requireEncryption')}
          </label>
          <label>
            <input
              type="checkbox"
              checked={ts.trackersOnly}
              onChange={(e) => patchTorrent({ trackersOnly: e.target.checked })}
            />{' '}
            {t('trackersOnly')}
          </label>
          <label>
            <input
              type="checkbox"
              checked={ts.enableIpv6Dht}
              onChange={(e) => patchTorrent({ enableIpv6Dht: e.target.checked })}
            />{' '}
            {t('enableIpv6Dht')}
          </label>

          {torrentAssoc?.supported && (
            <div className="settings-row toolbar" style={{ marginTop: 12 }}>
              <strong>{t('torrentAssocDefaultLabel')}</strong>
              <span className={`badge ${torrentAssoc.isDefault ? 'green-badge' : ''}`}>
                {torrentAssoc.isDefault ? t('torrentAssocIsDefault') : t('torrentAssocNotDefault')}
              </span>
              <div style={{ marginLeft: 'auto' }}>
                <button
                  className={torrentAssoc.isDefault ? '' : 'primary'}
                  disabled={registeringAssoc}
                  onClick={() => void handleRegisterTorrentAssoc()}
                >
                  {t('torrentAssocSetDefault')}
                </button>
              </div>
            </div>
          )}
        </section>

        {/* Media Cookies section */}
        <section>
          <h3>{t('mediaCookiesSection')}</h3>
          <p className="muted" style={{ fontSize: 12.5, marginTop: 0 }}>
            {t('mediaCookiesDesc')}
          </p>
          {MEDIA_COOKIE_FAMILIES.map(({ id, label }) => {
            const imported = cookieFamilies.includes(id);
            return (
              <div className="settings-row toolbar" key={id}>
                <strong style={{ minWidth: 110 }}>{label}</strong>
                <span className={`badge ${imported ? 'green-badge' : ''}`}>
                  {imported ? t('cookiesImported') : t('cookiesNotSet')}
                </span>
                <div style={{ marginLeft: 'auto', display: 'flex', gap: 8 }}>
                  <button onClick={() => void handleImportCookies(id)}>
                    {t('importCookies')}
                  </button>
                  {imported && (
                    <button className="danger" onClick={() => void handleDeleteCookies(id)}>
                      {t('deleteCookies')}
                    </button>
                  )}
                </div>
              </div>
            );
          })}
        </section>

        {/* Accounts / Connections */}
        <section>
          <div className="toolbar">
            <h3>{text('Accounts / Connections', 'Аккаунты / соединения')}</h3>
            <button onClick={() => run(api.refreshAccounts)}>{text('Refresh', 'Обновить')}</button>
            <button onClick={onAdd}>{t('connectStorage')}</button>
          </div>
          {accounts.map((a) => (
            <div className="settings-row" key={a.id}>
              <div className="toolbar">
                <ProviderIcon provider={a.provider} size={20} />
                <strong>{a.displayName}</strong>
                <span className="badge">
                  {a.status}
                  {a.backoffRemainingSeconds ? ` · ${a.backoffRemainingSeconds}s` : ''}
                </span>
                {!a.isDeletable && <span className="badge">rclone</span>}
              </div>
              {a.errorMessage && <p className="error-text">{a.errorMessage}</p>}
              <div className="toolbar">
                <button onClick={() => run(() => api.checkAccount(a.id))}>
                  {text('Check', 'Проверить')}
                </button>
                {a.isDeletable &&
                  (['google-drive', 'dropbox', 'onedrive'] as string[]).includes(a.provider) && (
                    <button
                      className={a.needsReconnect ? 'primary' : ''}
                      onClick={() => onReconnect(a, a.provider as CloudProvider)}
                    >
                      {t('reconnect')}
                    </button>
                  )}
                {a.isDeletable && (
                  <>
                    <button onClick={() => onRename(a)}>{t('rename')}</button>
                    <button onClick={() => onDelete(a)}>{text('Delete', 'Удалить')}</button>
                  </>
                )}
              </div>
            </div>
          ))}
        </section>

        {/* Components (using isComponentUsable so warning counts as usable) */}
        <section>
          <div className="toolbar">
            <h3>{text('Components', 'Компоненты')}</h3>
            <button
              disabled={
                componentDownloading ||
                components.length === 0 ||
                components.every(isComponentUsable)
              }
              onClick={() => void downloadComponents(api.downloadMissingComponents)}
            >
              {text('Download missing', 'Скачать недостающие')}
            </button>
            <button onClick={() => run(api.validateAllComponents)}>
              {text('Check all', 'Проверить все')}
            </button>
          </div>
          {components.map((c) => (
            <details className="settings-row" key={c.id}>
              <summary>
                <strong>{c.displayName}</strong> <span className="badge">{c.version || '—'}</span>{' '}
                <span className="badge">{c.source}</span>{' '}
                <span
                  className={`badge ${
                    c.state === 'ready'
                      ? 'success-text'
                      : c.state === 'warning'
                        ? 'warning-text'
                        : 'error-text'
                  }`}
                >
                  {c.state}
                </span>
                {componentProgress[c.id] && componentProgress[c.id].stage !== 'done' && (
                  <div className="component-progress">
                    {componentProgress[c.id].stage !== 'error' && (
                      <progress
                        aria-label={`${c.displayName}: ${componentProgress[c.id].stage}`}
                        {...(componentProgress[c.id].totalBytes
                          ? {
                              value: componentProgress[c.id].downloadedBytes,
                              max: componentProgress[c.id].totalBytes ?? 1,
                            }
                          : {})}
                      />
                    )}
                    <small>
                      {componentProgress[c.id].stage} ·{' '}
                      {formatBytes(componentProgress[c.id].downloadedBytes)}
                      {componentProgress[c.id].totalBytes != null
                        ? ` / ${formatBytes(componentProgress[c.id].totalBytes ?? 0)}`
                        : ''}
                      {componentProgress[c.id].message
                        ? ` · ${componentProgress[c.id].message}`
                        : ''}
                    </small>
                  </div>
                )}
              </summary>
              <p className="path">{c.path || '—'}</p>
              <p>
                {text('Architecture', 'Архитектура')}: {c.architecture || '—'} ·{' '}
                {text('Integrity', 'Целостность')}: {c.integrity}
              </p>
              {c.message && <p>{c.message}</p>}
              <div className="toolbar">
                {!isComponentUsable(c) && (
                  <button
                    disabled={componentDownloading}
                    onClick={() => void downloadComponents(() => api.downloadComponent(c.id))}
                  >
                    {text('Download', 'Скачать')}
                  </button>
                )}
                {c.source === 'downloaded' && (
                  <button
                    disabled={componentDownloading}
                    onClick={() => run(() => api.removeDownloadedComponent(c.id))}
                  >
                    {text('Remove downloaded', 'Удалить скачанный')}
                  </button>
                )}
                <button onClick={() => run(() => api.validateComponent(c.id))}>
                  {text('Check again', 'Проверить снова')}
                </button>
                <button
                  onClick={() =>
                    run(async () => {
                      const p = await api.pickExecutable(parentDir(c.path));
                      if (p) await api.setCustomComponentPath(c.id, p);
                    })
                  }
                >
                  {text('Choose file…', 'Выбрать файл…')}
                </button>
                {c.hasCustomPath && (
                  <button onClick={() => run(() => api.resetComponentPath(c.id))}>
                    {text('Reset to bundled', 'Вернуть встроенный')}
                  </button>
                )}
                {c.id === 'yt-dlp' && (
                  <button
                    disabled={checkingYtdlp || componentDownloading}
                    onClick={() => void handleCheckYtdlpUpdate()}
                  >
                    {checkingYtdlp ? t('checking') : t('checkYtdlpUpdate')}
                  </button>
                )}
              </div>
              {c.id === 'yt-dlp' && ytdlpUpdateInfo && (
                <div className="toolbar" style={{ marginTop: 8, marginBottom: 0 }}>
                  {ytdlpUpdateInfo.updateAvailable ? (
                    <>
                      <span className="badge accent">
                        {t('ytdlpUpdateAvailable', { version: ytdlpUpdateInfo.latestVersion })}
                      </span>
                      <button
                        className="primary"
                        disabled={componentDownloading}
                        onClick={() => void handleInstallYtdlpUpdate()}
                      >
                        {t('installYtdlpUpdate')}
                      </button>
                    </>
                  ) : (
                    <span className="badge green-badge">
                      {t('ytdlpUpToDate', {
                        version: ytdlpUpdateInfo.installedVersion || ytdlpUpdateInfo.latestVersion,
                      })}
                    </span>
                  )}
                </div>
              )}
            </details>
          ))}
        </section>

        <PrivacyNotice language={settings.language} />
        <AppFooter language={settings.language} run={run} />
      </section>
    </main>
  );
}
