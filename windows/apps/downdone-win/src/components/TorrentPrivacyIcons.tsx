import { Eye, EyeOff, Lock, LockOpen } from 'lucide-react';
import { createTranslator } from '../i18n/translations';
import type { Language, TorrentPrivacyModes } from '../types/ipc';

export function TorrentPrivacyIcons({ privacy, language }: {
  privacy: TorrentPrivacyModes;
  language: Language;
}) {
  const t = createTranslator(language);
  const encryptionLabel = `${t('requireEncryption')} · ${t(privacy.requireEncryption ? 'privacyOn' : 'privacyOff')}`;
  const anonymousLabel = `${t('anonymousMode')} · ${t(privacy.anonymousMode ? 'privacyOn' : 'privacyOff')}`;
  const EncryptionIcon = privacy.requireEncryption ? Lock : LockOpen;
  const AnonymousIcon = privacy.anonymousMode ? EyeOff : Eye;

  return (
    <span className="torrent-privacy-icons">
      <span role="img" aria-label={encryptionLabel} title={encryptionLabel} data-enabled={privacy.requireEncryption}>
        <EncryptionIcon size={14} aria-hidden="true" />
      </span>
      <span role="img" aria-label={anonymousLabel} title={anonymousLabel} data-enabled={privacy.anonymousMode}>
        <AnonymousIcon size={14} aria-hidden="true" />
      </span>
    </span>
  );
}
