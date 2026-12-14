import { useEffect, useState } from 'react';
import { api } from '../api/tauri';
import { createTranslator } from '../i18n/translations';
import { formatBytes } from '../utils/format';
import type {
  DownloadJobDto,
  Language,
  ReplaceLinkVerificationDto,
} from '../types/ipc';

export function ReplaceLinkModal({
  job,
  language,
  onClose,
}: {
  job: DownloadJobDto;
  language: Language;
  onClose: () => void;
}) {
  const t = createTranslator(language);
  const [candidateUrl, setCandidateUrl] = useState('');
  const [browserSessionId, setBrowserSessionId] = useState<string | null>(null);
  const [verification, setVerification] = useState<ReplaceLinkVerificationDto | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [confirmRestart, setConfirmRestart] = useState(false);

  useEffect(() => {
    let active = true;
    const unlistenPromise = api.onReplaceLinkCaptured((dto) => {
      if (!active || dto.jobId !== job.id) return;
      setCandidateUrl(dto.candidateUrl);
      setVerification(dto);
      setError(null);
    });
    return () => {
      active = false;
      void unlistenPromise.then((u) => u());
    };
  }, [job.id]);

  const handleClose = () => {
    void api.cancelReplaceDownloadLink(verification?.sessionId ?? null, browserSessionId);
    onClose();
  };

  const runVerify = async (allowFullPrefixRead: boolean) => {
    const trimmed = candidateUrl.trim();
    if (!trimmed) return;
    setBusy(true);
    setError(null);
    try {
      const dto = await api.verifyReplaceDownloadLink(
        job.id,
        trimmed,
        allowFullPrefixRead,
        null,
        false,
      );
      setVerification(dto);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const runCommit = async () => {
    if (!verification?.sessionId) return;
    setBusy(true);
    setError(null);
    try {
      await api.commitReplaceDownloadLink(verification.sessionId);
      onClose();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const runRestart = async () => {
    const trimmed = candidateUrl.trim();
    if (!trimmed) return;
    setBusy(true);
    setError(null);
    try {
      await api.restartDownloadWithNewLink(job.id, trimmed, true, null, false);
      onClose();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const openBrowser = async (urlOverride?: string | null) => {
    const target = (urlOverride ?? candidateUrl).trim();
    if (!target) {
      setError(t('replaceLinkEnterValidUrl'));
      return;
    }
    setBusy(true);
    setError(null);
    try {
      const sid = await api.openBrowserForReplaceLink(job.id, target);
      setBrowserSessionId(sid);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const canCommit =
    verification?.outcomeKind === 'verifiedDirectResume' && verification.sessionId !== null;

  const canOfferRestart =
    candidateUrl.trim().length > 0 &&
    verification !== null &&
    (['mismatch', 'rangeUnsupported', 'incompatiblePartialState'].includes(
      verification.outcomeKind,
    ) ||
      (verification.outcomeKind === 'verifiedDirectResume' && verification.isAmbiguousFilename));

  return (
    <div className="modal-backdrop" role="dialog" aria-modal="true" aria-label={t('replaceDownloadLinkTitle')}>
      <div className="modal-card" style={{ maxWidth: 560 }}>
        <div className="modal-header">
          <div>
            <h3>{t('replaceDownloadLinkTitle')}</h3>
            <p className="muted" style={{ marginTop: 4 }}>
              {t('replaceDownloadLinkSubtitle')}
            </p>
          </div>
          <button onClick={handleClose} disabled={busy}>
            {t('close')}
          </button>
        </div>

        <div className="surface-card" style={{ padding: 12, marginTop: 12 }}>
          <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: 12 }}>
            <strong style={{ wordBreak: 'break-all' }}>{job.name}</strong>
            {job.downloadedBytes > 0 && (
              <span className="pill">{t('savedBytesBadge', { bytes: formatBytes(job.downloadedBytes) })}</span>
            )}
          </div>
          <small className="path" style={{ display: 'block', marginTop: 4 }}>
            {job.destinationPath}
          </small>
        </div>

        <div style={{ marginTop: 14 }}>
          <label className="field-label">{t('newLinkLabel')}</label>
          <div style={{ display: 'flex', gap: 8, marginTop: 6 }}>
            <input
              type="url"
              value={candidateUrl}
              onChange={(e) => {
                setCandidateUrl(e.target.value);
                setVerification(null);
                setError(null);
                setConfirmRestart(false);
              }}
              placeholder="https://..."
              disabled={busy}
              style={{ flex: 1 }}
            />
            <button onClick={() => void openBrowser()} disabled={busy || !candidateUrl.trim()}>
              {t('openBrowser')}
            </button>
          </div>
        </div>

        {error && (
          <p className="error-text selectable" style={{ marginTop: 12 }}>
            {error}
          </p>
        )}

        {verification?.isAmbiguousFilename && (
          <div className="warning-banner" style={{ marginTop: 12 }}>
            <strong>{t('filenameDiffersTitle')}</strong>
            <p style={{ marginTop: 4 }}>
              {t('filenameDiffersBody', {
                offered: verification.suggestedFilename ?? '',
                expected: job.name,
              })}
            </p>
          </div>
        )}

        {verification && (
          <div style={{ marginTop: 12 }}>
            {verification.outcomeKind === 'verifiedDirectResume' && (
              <div className="success-banner">
                <strong>{t('identityVerifiedReady')}</strong>
                <p style={{ marginTop: 4 }}>
                  {(verification.resumeOffset ?? 0) > 0
                    ? t('resumingFromOffset', {
                        offset: formatBytes(verification.resumeOffset ?? 0),
                        wire: formatBytes(verification.verificationWireBytes ?? 0),
                      })
                    : t('sourceValidatedFreshStart')}
                </p>
              </div>
            )}

            {verification.outcomeKind === 'requiresPrefixVerification' && (
              <div className="info-banner">
                <strong>{t('prefixVerificationRequired')}</strong>
                <p style={{ marginTop: 4 }}>
                  {t('prefixVerificationBody', {
                    bytes: formatBytes(verification.prefixLength ?? 0),
                  })}
                </p>
                <div style={{ marginTop: 8 }}>
                  <button
                    className="primary"
                    onClick={() => void runVerify(true)}
                    disabled={busy}
                  >
                    {t('verifyPrefixAndResume')}
                  </button>
                </div>
              </div>
            )}

            {['mismatch', 'rangeUnsupported', 'incompatiblePartialState'].includes(
              verification.outcomeKind,
            ) && (
              <div className="warning-banner">
                <strong>{t('autoResumeBlockedTitle')}</strong>
                <p style={{ marginTop: 4 }}>{verification.message}</p>
                <p className="muted" style={{ marginTop: 4 }}>
                  {t('autoResumeBlockedHint')}
                </p>
              </div>
            )}

            {verification.outcomeKind === 'browserRequired' && (
              <div className="warning-banner">
                <strong>{t('browserConfirmationRequiredTitle')}</strong>
                <p style={{ marginTop: 4 }}>{verification.message}</p>
                {verification.pageUrl && (
                  <button
                    style={{ marginTop: 8 }}
                    onClick={() => void openBrowser(verification.pageUrl)}
                    disabled={busy}
                  >
                    {t('openBuiltInBrowser')}
                  </button>
                )}
              </div>
            )}

            {['policyBlocked', 'networkUnavailable'].includes(verification.outcomeKind) && (
              <p className="error-text selectable">{verification.message}</p>
            )}
          </div>
        )}

        {confirmRestart && (
          <div className="warning-banner" style={{ marginTop: 12 }}>
            <strong>{t('restartFromScratchConfirmTitle')}</strong>
            <p style={{ marginTop: 4 }}>
              {t('restartFromScratchConfirmBody', {
                size: job.totalBytes ? formatBytes(job.totalBytes) : t('theFullFile'),
              })}
            </p>
            <div style={{ display: 'flex', gap: 8, marginTop: 8 }}>
              <button className="danger" onClick={() => void runRestart()} disabled={busy}>
                {t('confirmRestartFromScratch')}
              </button>
              <button onClick={() => setConfirmRestart(false)} disabled={busy}>
                {t('cancel')}
              </button>
            </div>
          </div>
        )}

        <div className="modal-actions" style={{ marginTop: 18 }}>
          {canOfferRestart && !confirmRestart && (
            <button onClick={() => setConfirmRestart(true)} disabled={busy}>
              {t('restartFromScratch')}
            </button>
          )}
          <div style={{ flex: 1 }} />
          <button onClick={handleClose} disabled={busy}>
            {t('cancel')}
          </button>
          {canCommit ? (
            <button className="primary" onClick={() => void runCommit()} disabled={busy}>
              {t('resume')}
            </button>
          ) : (
            <button
              className="primary"
              onClick={() => void runVerify(false)}
              disabled={busy || !candidateUrl.trim()}
            >
              {t('verifyLink')}
            </button>
          )}
        </div>
      </div>
    </div>
  );
}
