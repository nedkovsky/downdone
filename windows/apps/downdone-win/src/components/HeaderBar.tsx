import { useEffect, useRef, useState } from 'react';
import {
  ArrowLeft,
  ChevronDown,
  Coffee,
  Maximize2,
  Minimize2,
  Moon,
  Power,
  Settings,
} from 'lucide-react';
import ddLogoUi from '../assets/dd-logo-ui.svg';
import type { Language } from '../types/ipc';
import { createTranslator } from '../i18n/translations';

export interface HeaderBarProps {
  updateAvailable?: boolean;
  title?: string;
  showLogo?: boolean;
  canGoBack?: boolean;
  backLabel?: string;
  preventSleep: boolean;
  sleepAfterDownloads: boolean;
  quitAfterDownloads: boolean;
  mini: boolean;
  language?: Language;
  onBack?: () => void;
  onTogglePreventSleep: () => void;
  onToggleSleepAfterDownloads: () => void;
  onToggleQuitAfterDownloads: () => void;
  onSettings: () => void;
  onToggleMini: () => void;
}

export function HeaderBar({
  updateAvailable,
  title = 'DownDone',
  showLogo = false,
  canGoBack,
  backLabel,
  preventSleep,
  sleepAfterDownloads,
  quitAfterDownloads,
  mini,
  language = 'system',
  onBack,
  onTogglePreventSleep,
  onToggleSleepAfterDownloads,
  onToggleQuitAfterDownloads,
  onSettings,
  onToggleMini,
}: HeaderBarProps) {
  const t = createTranslator(language);
  const [menuOpen, setMenuOpen] = useState(false);
  const wrapRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    if (!menuOpen) return;
    const onPointerDown = (event: MouseEvent) => {
      if (wrapRef.current && !wrapRef.current.contains(event.target as Node)) {
        setMenuOpen(false);
      }
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        setMenuOpen(false);
      }
    };
    document.addEventListener('mousedown', onPointerDown);
    document.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('mousedown', onPointerDown);
      document.removeEventListener('keydown', onKeyDown);
    };
  }, [menuOpen]);

  const activeClass = sleepAfterDownloads
    ? 'power-sleep-after'
    : quitAfterDownloads
      ? 'power-quit-after'
      : preventSleep
        ? 'no-sleep-active'
        : '';

  const buttonLabel = sleepAfterDownloads
    ? t('powerSleepAfterShort')
    : quitAfterDownloads
      ? t('powerQuitAfterShort')
      : preventSleep
        ? t('noSleep')
        : t('powerMenu');

  const buttonIcon = sleepAfterDownloads ? (
    <Moon size={13} />
  ) : quitAfterDownloads ? (
    <Power size={13} />
  ) : (
    <Coffee size={13} />
  );

  const activeNames: string[] = [];
  if (preventSleep) activeNames.push(t('noSleep'));
  if (sleepAfterDownloads) activeNames.push(t('sleepAfterDownloadsTitle'));
  if (quitAfterDownloads) activeNames.push(t('quitAfterDownloadsShort'));
  const helpTitle =
    activeNames.length > 0
      ? t('powerMenuTooltipActive', { items: activeNames.join(' · ') })
      : t('powerMenuTooltip');

  return (
    <header className="header-bar" data-tauri-drag-region>
      <div className="header-side">
        {canGoBack && (
          <button
            className="header-button"
            title={backLabel ?? t('back')}
            aria-label={backLabel ?? t('back')}
            onClick={onBack}
          >
            <ArrowLeft size={14} />
            {backLabel ?? t('back')}
          </button>
        )}
      </div>
      <div className="header-title" data-tauri-drag-region>
        {showLogo && (
          <img
            className="header-brand-logo"
            src={ddLogoUi}
            alt=""
            aria-hidden="true"
            draggable={false}
          />
        )}
        <span>{title}</span>
      </div>
      <div className="header-side header-right">
        <div className="power-menu-wrap" ref={wrapRef}>
          <button
            type="button"
            className={`header-button power-menu-button ${activeClass}`}
            aria-haspopup="menu"
            aria-expanded={menuOpen}
            aria-label={t('powerMenuTooltip')}
            title={helpTitle}
            onClick={() => setMenuOpen((open) => !open)}
          >
            {buttonIcon}
            {!mini && <span>{buttonLabel}</span>}
            <ChevronDown size={11} aria-hidden="true" />
          </button>

          {menuOpen && (
            <div className="power-menu-popover" role="menu" aria-label={t('powerMenuTooltip')}>
              <div className="power-menu-section">
                <div className="power-menu-section-title">{t('powerSectionDuring')}</div>
                <label className="power-menu-row">
                  <span className={`power-menu-row-icon ${preventSleep ? 'awake' : ''}`} aria-hidden="true">
                    <Coffee size={14} />
                  </span>
                  <span className="power-menu-row-copy">
                    <strong>{t('noSleep')}</strong>
                    <small>{t('keepPcAwakeDesc')}</small>
                  </span>
                  <input
                    type="checkbox"
                    role="switch"
                    className="settings-switch"
                    checked={preventSleep}
                    onChange={onTogglePreventSleep}
                  />
                </label>
              </div>

              <div className="power-menu-divider" />

              <div className="power-menu-section">
                <div className="power-menu-section-title">{t('powerSectionAfter')}</div>
                <label className="power-menu-row">
                  <span className={`power-menu-row-icon ${sleepAfterDownloads ? 'sleep' : ''}`} aria-hidden="true">
                    <Moon size={14} />
                  </span>
                  <span className="power-menu-row-copy">
                    <strong>{t('sleepAfterDownloadsTitle')}</strong>
                    <small>{t('sleepAfterDownloadsDesc')}</small>
                  </span>
                  <input
                    type="checkbox"
                    role="switch"
                    className="settings-switch"
                    checked={sleepAfterDownloads}
                    onChange={onToggleSleepAfterDownloads}
                  />
                </label>

                <label className="power-menu-row">
                  <span className={`power-menu-row-icon ${quitAfterDownloads ? 'quit' : ''}`} aria-hidden="true">
                    <Power size={14} />
                  </span>
                  <span className="power-menu-row-copy">
                    <strong>{t('quitAfterDownloadsShort')}</strong>
                    <small>{t('quitAfterDownloadsMenuDesc')}</small>
                  </span>
                  <input
                    type="checkbox"
                    role="switch"
                    className="settings-switch"
                    checked={quitAfterDownloads}
                    onChange={onToggleQuitAfterDownloads}
                  />
                </label>
              </div>
            </div>
          )}
        </div>

        <button
          className="header-button icon-button"
          aria-label={t('settings')}
          title={t('settings')}
          onClick={onSettings}
        >
          <Settings size={15} />
          {updateAvailable && (
            <span
              className="update-dot"
              aria-label={language === 'ru' ? 'Доступно обновление' : 'Update available'}
            />
          )}
        </button>
        <button
          className="header-button icon-button"
          aria-label={mini ? t('normal') : t('mini')}
          title={mini ? t('normal') : t('mini')}
          onClick={onToggleMini}
        >
          {mini ? <Maximize2 size={14} /> : <Minimize2 size={14} />}
        </button>
      </div>
    </header>
  );
}
