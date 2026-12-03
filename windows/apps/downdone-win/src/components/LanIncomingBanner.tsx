import { api } from '../api/tauri';
import { createTranslator } from '../i18n/translations';
import { formatBytes } from '../utils/format';
import type { LanIncomingRequestInfo, Language } from '../types/ipc';

export function LanIncomingBanner({
  request,
  language = 'system',
  onError,
}: {
  request: LanIncomingRequestInfo;
  language?: Language;
  onError: (e: unknown) => void;
}) {
  const t = createTranslator(language);
  const o = request.offer;
  const device = o.os === 'mobile' ? t('phone') : o.os === 'macos' ? 'macOS' : 'Windows';
  return (
    <div className="global-toast" role="dialog" aria-label={t('incomingShare')}>
      <div>
        <strong>{o.senderName}</strong>{' '}
        <span className="badge">{device}</span>
        <p style={{ margin: '6px 0 8px', fontSize: 12 }}>
          {o.shareName} · {o.fileCount} {o.fileCount === 1 ? t('file') : t('files')} ·{' '}
          {formatBytes(o.totalBytes)}
        </p>
        <div className="toolbar" style={{ marginBottom: 0 }}>
          <button
            className="primary"
            onClick={() => void api.lanAcceptIncoming(request.id).catch(onError)}
          >
            {t('accept')}
          </button>
          <button onClick={() => void api.lanDeclineIncoming(request.id).catch(onError)}>
            {t('decline')}
          </button>
        </div>
      </div>
    </div>
  );
}
