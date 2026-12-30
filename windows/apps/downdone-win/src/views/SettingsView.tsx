import { useEffect, useRef, useState, type ReactNode } from 'react';
import { Archive, ChevronRight, Cloud, Cookie, Download, Eye, Globe, Network, Package, Paintbrush, Radio, Shield } from 'lucide-react';
import { AppUpdatesSection } from '../updates/AppUpdatesSection';
import type { AppUpdater } from '../updates/useAppUpdater';
import { AppFooter } from '../components/AppFooter';
import { ProviderIcon } from '../components/ProviderIcon';
import { PrivacyNotice } from '../components/PrivacyNotice';
import { TorrentSettingsSection } from './TorrentSettingsSection';
import { api } from '../api/tauri';
import { SUPPORTED_LANGUAGES, createTranslator, resolveLanguage } from '../i18n/translations';
import { formatBytes } from '../utils/format';
import { isComponentUsable } from '../types/ipc';
import type {
  AccountDto,
  AppSettings,
  ArchiveCacheStatsDto,
  CloudProvider,
  ComponentDownloadProgressDto,
  ComponentStatusDto,
  ComponentUpdateOfferDto,
  LanSnapshot,
  P2pConnectivitySettings,
  P2pConnectivityTestDto,
  PreviewCacheStatsDto,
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

function SettingsField({ title, description, children }: {
  title: string;
  description?: string;
  children: ReactNode;
}) {
  return <label className="settings-field">
    <span className="settings-field-copy">
      <span>{title}</span>
      {description && <small className="muted">{description}</small>}
    </span>
    {children}
  </label>;
}

export function SettingsView({
  updater,
  lan,
  onLanError,
  settings,
  focusSection,
  accounts,
  components,
  componentProgress,
  componentDownloading,
  componentUpdates,
  checkingComponentUpdates,
  componentUpdatesStatus,
  onCheckComponentUpdates,
  onUpdateComponent,
  onUpdateAllComponents,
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
  focusSection?: 'p2p';
  accounts: AccountDto[];
  components: ComponentStatusDto[];
  componentProgress: Record<string, ComponentDownloadProgressDto>;
  componentDownloading: boolean;
  componentUpdates: ComponentUpdateOfferDto[];
  checkingComponentUpdates: boolean;
  componentUpdatesStatus: string | null;
  onCheckComponentUpdates: () => Promise<void>;
  onUpdateComponent: (id: string) => Promise<void>;
  onUpdateAllComponents: () => Promise<void>;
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
  const [previewCacheStats, setPreviewCacheStats] = useState<PreviewCacheStatsDto | null>(null);
  const [clearingPreviewCache, setClearingPreviewCache] = useState(false);
  const [archiveCacheStats, setArchiveCacheStats] = useState<ArchiveCacheStatsDto | null>(null);
  const [clearingArchiveCache, setClearingArchiveCache] = useState(false);
  const [testingP2p, setTestingP2p] = useState(false);
  const [p2pReport, setP2pReport] = useState<P2pConnectivityTestDto | null>(null);
  const p2pCardRef = useRef<HTMLElement | null>(null);

  useEffect(() => {
    if (focusSection === 'p2p') {
      p2pCardRef.current?.scrollIntoView?.({ behavior: 'smooth', block: 'start' });
    }
  }, [focusSection]);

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
    void api
      .previewCacheStats()
      .then((stats) => {
        if (active) setPreviewCacheStats(stats);
      })
      .catch(() => {});
    void api
      .archiveCacheStats()
      .then((stats) => {
        if (active) setArchiveCacheStats(stats);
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

  const p2p = settings.p2pConnectivity;
  const p2pEnabledCount = [
    p2p.enableIceTcp,
    p2p.enableExtraStunServers,
    p2p.enablePortMapping,
    p2p.enableIpv6,
  ].filter(Boolean).length;
  const p2pAllEnabled = p2pEnabledCount === 4;

  const patchP2p = (p: Partial<P2pConnectivitySettings>) => {
    void update({
      ...settings,
      p2pConnectivity: { ...p2p, ...p },
    });
  };

  const handleTestP2pConnectivity = async () => {
    setTestingP2p(true);
    try {
      const res = await api.testP2pConnectivity(p2p.enableExtraStunServers, p2p.enablePortMapping);
      setP2pReport(res);
    } catch (e) {
      onLanError(e);
    } finally {
      setTestingP2p(false);
    }
  };

  const handleSaveDeviceName = async () => {
    const trimmed = deviceNameInput.trim();
    if (savingDeviceName || !trimmed || trimmed === (settings.lanDeviceName ?? lan?.deviceName ?? '')) return;
    setSavingDeviceName(true);
    try {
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

  const handleClearPreviewCache = async () => {
    setClearingPreviewCache(true);
    try {
      const freed = await api.previewCacheClear();
      const updated = await api.previewCacheStats();
      setPreviewCacheStats(updated);
      onToast(`${t('previewCacheCleared')} (${formatBytes(freed)})`);
    } catch (e) {
      onLanError(e);
    } finally {
      setClearingPreviewCache(false);
    }
  };

  const handleClearArchiveCache = async () => {
    setClearingArchiveCache(true);
    try {
      const freed = await api.archiveCacheClear();
      const updated = await api.archiveCacheStats();
      setArchiveCacheStats(updated);
      onToast(`${t('archiveCacheCleared')} (${formatBytes(freed)})`);
    } catch (e) {
      onLanError(e);
    } finally {
      setClearingArchiveCache(false);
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

  const proposedDeviceName = deviceNameInput.trim();
  const lanReport = lan ? [
    `Windows · receive=${lan.receivingEnabled} browse=${lan.browsingEnabled} peers=${lan.peers.length}`,
    ...(lan.diagnostics ?? []),
  ].join('\n') : '';

  return (
    <main className="page settings-page" aria-labelledby="settings-title">
      <div className="settings-panel">
        <h2 className="settings-title" id="settings-title">{t('settings')}</h2>

        <AppUpdatesSection
          updater={updater}
          settings={settings}
          onAutomaticChange={(enabled) => patch({ automaticallyCheckForUpdates: enabled })}
        />

        <section className="settings-card" aria-labelledby="appearance-heading">
          <div className="settings-field">
            <div className="settings-field-copy">
              <h3 id="appearance-heading"><Paintbrush size={18} aria-hidden="true" />{text('Appearance', 'Внешний вид')}</h3>
              <small className="muted">{text('System theme follows your Windows appearance.', 'Системная тема соответствует оформлению Windows.')}</small>
            </div>
            <div className="settings-theme" role="group" aria-label={text('Theme', 'Тема')}>
              {(['system', 'light', 'dark'] as const).map((theme) => (
                <button
                  key={theme}
                  className="seg-btn"
                  aria-pressed={settings.themePreference === theme}
                  onClick={() => patch({ themePreference: theme })}
                >
                  {theme === 'system' ? text('System', 'Системная') : theme === 'light' ? text('Light', 'Светлая') : text('Dark', 'Тёмная')}
                </button>
              ))}
            </div>
          </div>
          <SettingsField title={t('closeBehaviorLabel')} description={text('Choose what happens when you close the main window.', 'Выберите действие при закрытии главного окна.')}>
            <select value={settings.closeBehavior} onChange={(e) => patch({ closeBehavior: e.target.value as AppSettings['closeBehavior'] })}>
              <option value="ask">{t('closeBehaviorAsk')}</option>
              <option value="minimizeToTray">{t('closeBehaviorMinimize')}</option>
              <option value="quit">{t('closeBehaviorQuit')}</option>
            </select>
          </SettingsField>
          <label className="settings-toggle">
            <input
              type="checkbox"
              role="switch"
              className="settings-switch"
              checked={settings.quitAfterDownloads}
              onChange={(e) => patch({ quitAfterDownloads: e.target.checked })}
            />
            <span className="settings-field-copy">
              <span>{t('quitAfterDownloadsTitle')}</span>
              <small className="muted">{t('quitAfterDownloadsDesc')}</small>
            </span>
          </label>
        </section>

        <section className="settings-card" aria-labelledby="language-heading">
          <div className="settings-field">
            <div className="settings-field-copy">
              <h3 id="language-heading"><Globe size={18} aria-hidden="true" />{text('Language', 'Язык')}</h3>
              <small className="muted" id="language-description">{text('Changes the interface language immediately without restarting.', 'Язык интерфейса меняется сразу, без перезапуска.')}</small>
            </div>
            <select aria-labelledby="language-heading" aria-describedby="language-description" value={settings.language} onChange={(e) => patch({ language: e.target.value as AppSettings['language'] })}>
              <option value="system">{t('systemLanguage')}</option>
              {SUPPORTED_LANGUAGES.map((lang) => <option key={lang.code} value={lang.code}>{lang.nativeName}</option>)}
            </select>
          </div>
        </section>

        <section className="settings-card" aria-labelledby="lan-heading">
          <h3 id="lan-heading"><Network size={18} aria-hidden="true" />{t('nearbyDevices')}</h3>
          <label className="settings-toggle">
            <input
              type="checkbox" role="switch" className="settings-switch"
              checked={lan?.receivingEnabled ?? settings.lanReceivingEnabled}
              onChange={(e) => {
                void api.lanSetReceiving(e.target.checked)
                  .then(() => api.getSettings())
                  .then(onSyncSettings)
                  .catch(onLanError);
              }}
            />
            <span>{text('Receive files on the local network', 'Принимать файлы в локальной сети')}</span>
          </label>
          {lan?.hasTrustedSenders && (
            <div className="settings-actions">
              <button type="button" onClick={() => void api.lanForgetTrustedSenders().catch(onLanError)}>
                {t('forgetTrustedDevices')}
              </button>
            </div>
          )}
          <form className="settings-device" onSubmit={(e) => { e.preventDefault(); void handleSaveDeviceName(); }}>
            <label htmlFor="settings-device-name">{t('deviceName')}</label>
            <div className="settings-actions">
              <input id="settings-device-name" type="text" value={deviceNameInput} placeholder={t('deviceNamePlaceholder')} onChange={(e) => setDeviceNameInput(e.target.value)} />
              <button type="submit" disabled={savingDeviceName || !proposedDeviceName || proposedDeviceName === (settings.lanDeviceName ?? lan?.deviceName ?? '')}>{t('save')}</button>
            </div>
          </form>
          {lan && (
            <details className="lan-diagnostics">
              <summary>LAN · mDNS / TCP</summary>
              <pre className="selectable">{lanReport}</pre>
              <button type="button"
                onClick={() => void navigator.clipboard.writeText(lanReport).catch(onLanError)}>
                {t('copy')}
              </button>
            </details>
          )}
          {lan?.discoveryError && <p className="warning-text" role="alert">{lan.discoveryError}</p>}
        </section>

        <section
          ref={p2pCardRef}
          id="p2p-connectivity-card"
          className="settings-card"
          aria-labelledby="p2p-connectivity-heading"
        >
          <div className="settings-field">
            <div className="settings-field-copy">
              <h3 id="p2p-connectivity-heading">
                <Radio size={18} aria-hidden="true" />
                {t('p2pConnectivityTitle')}
                {p2pEnabledCount > 0 && <span className="badge">{p2pEnabledCount} / 4</span>}
              </h3>
              <small className="muted">{t('p2pConnectivityDesc')}</small>
            </div>
            <label className="settings-toggle" style={{ margin: 0 }}>
              <input
                type="checkbox"
                role="switch"
                className="settings-switch"
                checked={p2pAllEnabled}
                onChange={(e) => {
                  const v = e.target.checked;
                  patchP2p({
                    enableIceTcp: v,
                    enableExtraStunServers: v,
                    enablePortMapping: v,
                    enableIpv6: v,
                  });
                }}
              />
              <span>{t('p2pEnableAll')}</span>
            </label>
          </div>
          <label className="settings-toggle">
            <input
              type="checkbox"
              checked={p2p.enableIceTcp}
              onChange={(e) => patchP2p({ enableIceTcp: e.target.checked })}
            />
            <span>
              <span>{t('p2pIceTcpTitle')}</span>
              <br />
              <small className="muted">{t('p2pIceTcpDesc')}</small>
            </span>
          </label>
          <label className="settings-toggle">
            <input
              type="checkbox"
              checked={p2p.enableExtraStunServers}
              onChange={(e) => patchP2p({ enableExtraStunServers: e.target.checked })}
            />
            <span>
              <span>{t('p2pExtraStunTitle')}</span>
              <br />
              <small className="muted">{t('p2pExtraStunDesc')}</small>
            </span>
          </label>
          <label className="settings-toggle">
            <input
              type="checkbox"
              checked={p2p.enablePortMapping}
              onChange={(e) => patchP2p({ enablePortMapping: e.target.checked })}
            />
            <span>
              <span>{t('p2pPortMappingTitle')}</span>
              <br />
              <small className="muted">{t('p2pPortMappingDesc')}</small>
            </span>
          </label>
          <label className="settings-toggle">
            <input
              type="checkbox"
              checked={p2p.enableIpv6}
              onChange={(e) => patchP2p({ enableIpv6: e.target.checked })}
            />
            <span>
              <span>{t('p2pIpv6Title')}</span>
              <br />
              <small className="muted">{t('p2pIpv6Desc')}</small>
            </span>
          </label>
          <div className="settings-actions" style={{ marginTop: 10 }}>
            <button type="button" disabled={testingP2p} onClick={() => void handleTestP2pConnectivity()}>
              {testingP2p ? t('p2pTesting') : t('p2pTestConnectivity')}
            </button>
            <small className="muted">{t('p2pApplyHint')}</small>
          </div>
          {p2pReport && (
            <div style={{ marginTop: 10, display: 'grid', gap: 4 }}>
              <small className={p2pReport.primaryStunOk ? 'muted' : 'warning-text'}>
                {p2pReport.primaryStunOk
                  ? t('p2pPrimaryStunOk', { addr: p2pReport.primaryStunMapped ?? '' })
                  : t('p2pPrimaryStunFail')}
              </small>
              {p2pReport.backupStunChecked && (
                <small className={p2pReport.backupStunOk ? 'muted' : 'warning-text'}>
                  {p2pReport.backupStunOk
                    ? t('p2pBackupStunOk', { addr: p2pReport.backupStunMapped ?? '' })
                    : t('p2pBackupStunFail')}
                </small>
              )}
              {p2pReport.routerChecked && (
                <small className={p2pReport.routerKind ? 'muted' : 'warning-text'}>
                  {p2pReport.routerKind
                    ? t('p2pRouterOk', { kind: p2pReport.routerKind })
                    : t('p2pRouterFail')}
                </small>
              )}
            </div>
          )}
        </section>

        <TorrentSettingsSection
          settings={settings.torrentSettings}
          language={settings.language}
          onChange={patchTorrent}
          clearingCache={clearingCache}
          onClearCache={() => void handleClearTorrentCache()}
          association={torrentAssoc}
          registering={registeringAssoc}
          onRegister={() => void handleRegisterTorrentAssoc()}
        />

        <section className="settings-card" aria-labelledby="downloads-heading">
          <h3 id="downloads-heading"><Download size={18} aria-hidden="true" />{text('Downloads', 'Загрузки')}</h3>
          <div className="settings-folder">
            <span>{text('Default download folder', 'Папка загрузок')}</span>
            <div className="settings-actions">
              <span className="path selectable">{settings.defaultDownloadDir || text('Default', 'По умолчанию')}</span>
              <button onClick={() => run(async () => {
                const p = await api.pickDownloadFolder(settings.defaultDownloadDir);
                if (p) await update({ ...settings, defaultDownloadDir: p });
              })}>{text('Choose…', 'Выбрать…')}</button>
              <button disabled={!settings.defaultDownloadDir} onClick={() => patch({ defaultDownloadDir: null })}>{text('Reset', 'Сбросить')}</button>
            </div>
          </div>
          <SettingsField title={text('Max concurrent downloads', 'Одновременные загрузки')}>
            <input type="number" min={1} max={8} value={settings.maxConcurrentDownloads} onChange={(e) => patch({ maxConcurrentDownloads: Math.max(1, Math.min(8, Number(e.target.value) || 1)) })} />
          </SettingsField>
          <SettingsField title={text('Overwrite conflicts', 'При совпадении файлов')}>
            <select value={settings.overwriteBehavior} onChange={(e) => patch({ overwriteBehavior: e.target.value as AppSettings['overwriteBehavior'] })}>
              <option value="ask">{text('Ask', 'Спрашивать')}</option>
              <option value="skip">{t('skip')}</option>
              <option value="replace">{t('replace')}</option>
            </select>
          </SettingsField>
          <label className="settings-toggle">
            <input type="checkbox" checked={settings.preventSleep} onChange={(e) => patch({ preventSleep: e.target.checked })} />
            <span>{text('Prevent sleep during downloads', 'Не переходить в сон при загрузках')}</span>
          </label>
        </section>

        <section className="settings-card" aria-labelledby="preview-cache-heading">
          <div className="settings-card-header">
            <h3 id="preview-cache-heading"><Eye size={18} aria-hidden="true" />{t('previewCache')}</h3>
            <div className="settings-actions">
              <button
                type="button"
                disabled={clearingPreviewCache || (previewCacheStats?.totalBytes ?? 0) === 0}
                onClick={() => void handleClearPreviewCache()}
              >
                {t('clearPreviewCache')}
              </button>
            </div>
          </div>
          <p className="settings-help">
            {t('previewCacheUsage', {
              used: formatBytes(previewCacheStats?.totalBytes ?? 0),
              limit: formatBytes(previewCacheStats?.maxBytes ?? 500 * 1024 * 1024),
            })}
          </p>
        </section>

        <section className="settings-card" aria-labelledby="archive-cache-heading">
          <div className="settings-card-header">
            <h3 id="archive-cache-heading">
              <Archive size={18} aria-hidden="true" />
              {t('archiveCatalogCache')}
            </h3>
            <div className="settings-actions">
              <button
                type="button"
                disabled={clearingArchiveCache || (archiveCacheStats?.totalBytes ?? 0) === 0}
                onClick={() => void handleClearArchiveCache()}
              >
                {t('clearArchiveCache')}
              </button>
            </div>
          </div>
          <p className="settings-help">
            {t('archiveCacheUsage', {
              used: formatBytes(archiveCacheStats?.totalBytes ?? 0),
              limit: formatBytes(archiveCacheStats?.maxBytes ?? 100 * 1024 * 1024),
              count: archiveCacheStats?.itemCount ?? 0,
            })}
          </p>
        </section>

        <section className="settings-card" aria-labelledby="components-heading">
          <div className="settings-card-header">
            <h3 id="components-heading"><Package size={18} aria-hidden="true" />{text('Components', 'Компоненты')}</h3>
            <div className="settings-actions">
              <button disabled={checkingComponentUpdates || componentDownloading} onClick={() => void onCheckComponentUpdates()}>
                {checkingComponentUpdates ? t('checking') : t('checkComponentUpdates')}
              </button>
              <button disabled={componentDownloading || components.length === 0 || components.every(isComponentUsable)} onClick={() => void downloadComponents(api.downloadMissingComponents)}>{text('Download missing', 'Скачать недостающие')}</button>
              <button onClick={() => run(api.validateAllComponents)}>{text('Check all', 'Проверить все')}</button>
            </div>
          </div>
          <p className="settings-help">{text('Components can be bundled, downloaded, or installed separately. A missing component does not disable other downloads.', 'Компоненты могут быть встроены, скачаны или установлены отдельно. Отсутствие компонента не мешает другим типам загрузок.')}</p>
          {componentUpdates.length > 0 && (
            <div className="settings-row settings-update-result" style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 10 }}>
              <span className="badge accent">{t('componentUpdatesAvailable', { count: String(componentUpdates.length) })}</span>
              <button type="button" className="primary" disabled={componentDownloading} onClick={() => void onUpdateAllComponents()}>
                {t('updateAllComponents')}
              </button>
            </div>
          )}
          {componentUpdates.length === 0 && componentUpdatesStatus && (
            <p className="settings-help">{componentUpdatesStatus}</p>
          )}
          {components.map((c) => {
            const updateOffer = componentUpdates.find((o) => o.id === c.id);
            return (
            <details className="settings-row settings-component" key={c.id}>
              <summary>
                <span className="settings-component-name">
                  <strong>{c.displayName}</strong>
                  <span className="muted">{c.version || '—'}</span>
                  {updateOffer && <span className="badge accent">→ {updateOffer.availableVersion}</span>}
                </span>
                <span className="settings-actions">
                  <span className="badge">{c.source}</span>
                  <span className={`badge ${c.state === 'ready' ? 'success-text' : c.state === 'warning' ? 'warning-text' : 'error-text'}`}>{c.state}</span>
                </span>
              </summary>
              <p className="path selectable">{c.path || '—'}</p>
              <p>{text('Architecture', 'Архитектура')}: {c.architecture || '—'} · {text('Integrity', 'Целостность')}: {c.integrity}</p>
              {c.message && <p>{c.message}</p>}
              <div className="settings-actions">
                {updateOffer && (
                  <button type="button" className="primary" disabled={componentDownloading} onClick={() => void onUpdateComponent(c.id)}>
                    {t('updateComponent')} ({updateOffer.availableVersion})
                  </button>
                )}
                {!isComponentUsable(c) && <button disabled={componentDownloading} onClick={() => void downloadComponents(() => api.downloadComponent(c.id))}>{text('Download', 'Скачать')}</button>}
                {c.source === 'downloaded' && <button disabled={componentDownloading} onClick={() => run(() => api.removeDownloadedComponent(c.id))}>{text('Remove downloaded', 'Удалить скачанный')}</button>}
                <button onClick={() => run(api.validateComponent.bind(null, c.id))}>{text('Check again', 'Проверить снова')}</button>
                <button onClick={() => run(async () => {
                  const p = await api.pickExecutable(parentDir(c.path));
                  if (p) await api.setCustomComponentPath(c.id, p);
                })}>{text('Choose file…', 'Выбрать файл…')}</button>
                {c.hasCustomPath && <button onClick={() => run(() => api.resetComponentPath(c.id))}>{text('Reset to bundled', 'Вернуть встроенный')}</button>}
                {c.id === 'yt-dlp' && <button disabled={checkingYtdlp || componentDownloading} onClick={() => void handleCheckYtdlpUpdate()}>{checkingYtdlp ? t('checking') : t('checkYtdlpUpdate')}</button>}
              </div>
              {c.id === 'yt-dlp' && ytdlpUpdateInfo && <div className="settings-actions settings-update-result">
                {ytdlpUpdateInfo.updateAvailable ? <>
                  <span className="badge accent">{t('ytdlpUpdateAvailable', { version: ytdlpUpdateInfo.latestVersion })}</span>
                  <button className="primary" disabled={componentDownloading} onClick={() => void handleInstallYtdlpUpdate()}>{t('installYtdlpUpdate')}</button>
                </> : <span className="badge green-badge">{t('ytdlpUpToDate', { version: ytdlpUpdateInfo.installedVersion || ytdlpUpdateInfo.latestVersion })}</span>}
              </div>}
            </details>
            );
          })}
          {components.filter((c) => componentProgress[c.id] && componentProgress[c.id].stage !== 'done').map((c) => {
            const progress = componentProgress[c.id];
            return <div className="component-progress" key={c.id} role="status">
              <strong>{c.displayName}</strong>
              {progress.stage !== 'error' && <progress aria-label={`${c.displayName}: ${progress.stage}`} {...(progress.totalBytes ? { value: progress.downloadedBytes, max: progress.totalBytes } : {})} />}
              <small>{progress.stage} · {formatBytes(progress.downloadedBytes)}{progress.totalBytes != null ? ` / ${formatBytes(progress.totalBytes)}` : ''}{progress.message ? ` · ${progress.message}` : ''}</small>
            </div>;
          })}
        </section>

        <section className="settings-card" aria-labelledby="accounts-heading">
          <div className="settings-card-header">
            <h3 id="accounts-heading"><Cloud size={18} aria-hidden="true" />{text('Cloud Storage Connections', 'Подключения облачных хранилищ')}</h3>
            <div className="settings-actions">
              <button onClick={() => run(api.refreshAccounts)}>{text('Refresh', 'Обновить')}</button>
              <button onClick={onAdd}>{t('connectStorage')}</button>
            </div>
          </div>
          {accounts.length === 0 && <p className="settings-help">{text('No cloud storage connections yet.', 'Облачные хранилища пока не подключены.')}</p>}
          {accounts.map((a) => (
            <div className="settings-row settings-account" key={a.id}>
              <div className="settings-item">
                <div className="settings-item-copy">
                  <ProviderIcon provider={a.provider} size={20} />
                  <strong>{a.displayName}</strong>
                  <span className="badge">{a.status}{a.backoffRemainingSeconds ? ` · ${a.backoffRemainingSeconds}s` : ''}</span>
                  {!a.isDeletable && <span className="badge">rclone</span>}
                </div>
                <div className="settings-actions">
                  <button onClick={() => run(() => api.checkAccount(a.id))}>{text('Check', 'Проверить')}</button>
                  {a.isDeletable && (['google-drive', 'dropbox', 'onedrive'] as string[]).includes(a.provider) && <button className={a.needsReconnect || a.uploadAuthorization === 'requiresReconnect' ? 'primary' : ''} onClick={() => onReconnect(a, a.provider as CloudProvider)}>{t('reconnect')}</button>}
                  {a.isDeletable && <>
                    <button onClick={() => onRename(a)}>{t('rename')}</button>
                    <button onClick={() => onDelete(a)}>{a.source === 'localFolder' ? t('disconnectPhone') : text('Delete', 'Удалить')}</button>
                  </>}
                </div>
              </div>
              {a.errorMessage && <p className="error-text">{a.errorMessage}</p>}
            </div>
          ))}
        </section>

        <details className="settings-card settings-cookies">
          <summary>
            <h3><Cookie size={18} aria-hidden="true" />{t('mediaCookiesSection')}</h3>
            <ChevronRight size={16} aria-hidden="true" />
          </summary>
          <p className="settings-help">{t('mediaCookiesDesc')}</p>
          {MEDIA_COOKIE_FAMILIES.map(({ id, label }) => {
            const imported = cookieFamilies.includes(id);
            return (
              <div className="settings-row settings-item" key={id}>
                <div className="settings-item-copy">
                  <strong>{label}</strong>
                  <span className={`badge ${imported ? 'green-badge' : ''}`}>{imported ? t('cookiesImported') : t('cookiesNotSet')}</span>
                </div>
                <div className="settings-actions">
                  <button aria-label={`${label}: ${t('importCookies')}`} onClick={() => void handleImportCookies(id)}>{t('importCookies')}</button>
                  {imported && <button aria-label={`${label}: ${t('deleteCookies')}`} onClick={() => void handleDeleteCookies(id)}>{t('deleteCookies')}</button>}
                </div>
              </div>
            );
          })}
        </details>

        <div className="settings-card settings-privacy">
          <Shield size={18} aria-hidden="true" />
          <PrivacyNotice language={settings.language} />
        </div>
        <AppFooter language={settings.language} run={run} />
      </div>
    </main>
  );
}
