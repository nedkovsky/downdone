import { useState } from 'react';
import { createTranslator } from '../i18n/translations';
import { needsP2pConnectivityHint } from '../p2p/crypto';
import type { Language, P2pConnectivitySettings } from '../types/ipc';

export function P2pConnectivityHintBanner({
  mode,
  language,
  connectivity,
  onEnableMethods,
  onOpenSettings,
}: {
  mode: 'p2p' | 'torrent';
  language: Language;
  connectivity: P2pConnectivitySettings;
  onEnableMethods: (mode: 'p2p' | 'torrent') => Promise<void> | void;
  onOpenSettings: () => void;
}) {
  const t = createTranslator(language);
  const [saving, setSaving] = useState(false);
  const [justEnabled, setJustEnabled] = useState(false);

  const needsHelp = needsP2pConnectivityHint(connectivity, mode);
  if (!needsHelp && !justEnabled) {
    return null;
  }

  if (justEnabled) {
    return (
      <div className="banner-p2p-hint-success" role="status">
        {t(mode === 'p2p' ? 'p2pHintEnabledNotice' : 'p2pHintTorrentEnabledNotice')}
      </div>
    );
  }

  const handleEnable = async () => {
    if (saving) return;
    setSaving(true);
    try {
      await onEnableMethods(mode);
      setJustEnabled(true);
    } finally {
      setSaving(false);
    }
  };

  return (
    <div className="banner-p2p-hint" role="note">
      <p>
        {t(mode === 'p2p' ? 'p2pHintBody' : 'p2pHintTorrentBody')}
      </p>
      <div className="toolbar" style={{ marginBottom: 0 }}>
        <button
          type="button"
          className="primary"
          disabled={saving}
          onClick={() => void handleEnable()}
        >
          {t(mode === 'p2p' ? 'p2pHintEnableAll' : 'p2pHintEnableTorrentMethods')}
        </button>
        <button type="button" onClick={onOpenSettings}>
          {t('p2pHintOpenSettings')}
        </button>
      </div>
    </div>
  );
}
