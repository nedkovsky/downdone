import { Cloud, HardDrive } from 'lucide-react';
import googleDrive from '../../../../../assets/providers/google-drive.png';
import dropbox from '../../../../../assets/providers/dropbox.png';
import yandexDisk from '../../../../../assets/providers/yandex-disk.png';

const marks: Record<string, string> = {
  'google-drive': googleDrive,
  dropbox,
  'yandex-disk': yandexDisk,
  yandex: yandexDisk,
};

export function ProviderIcon({ provider, size = 20 }: { provider?: string; size?: number }) {
  const src = provider ? marks[provider] : undefined;
  // Compensate for the original assets' transparent padding without changing the marks.
  const scale = provider === 'dropbox' ? 1.45 : provider === 'google-drive' ? 1.1 : 1;
  if (src) return <img className="provider-icon" src={src} alt="" aria-hidden="true" width={size} height={size} style={{ transform: `scale(${scale})` }}/>;
  const Icon = provider === 'onedrive' || provider === 'icloud-drive' ? Cloud : HardDrive;
  return <Icon className="provider-icon" size={size} aria-hidden="true"/>;
}
