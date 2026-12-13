import { useCallback, useEffect, useRef, useState } from 'react';
import {
  ChevronLeft,
  ChevronRight,
  Download,
  Maximize2,
  Minimize2,
  RotateCw,
  X,
  ZoomIn,
  ZoomOut,
} from 'lucide-react';
import { api } from '../api/tauri';
import { PdfPreviewCanvas } from './PdfPreviewCanvas';
import { errorMessage } from './RenameAccountModal';
import { createTranslator } from '../i18n/translations';
import type { Language, PreviewOpenDto, PreviewTargetDto } from '../types/ipc';
import { formatBytes } from '../utils/format';
import { computeActualPixelZoom, getNextPreviewIndex, isPdfFileName } from '../utils/preview';

export interface PreviewModalItem {
  id: string;
  name: string;
  sizeBytes: number | null;
  target: PreviewTargetDto;
}

export function CloudPreviewModal({
  items,
  initialIndex,
  language,
  onClose,
  onDownloadOriginal,
}: {
  items: PreviewModalItem[];
  initialIndex: number;
  language: Language;
  onClose: () => void;
  onDownloadOriginal?: (item: PreviewModalItem) => void;
}) {
  const t = createTranslator(language);
  const [index, setIndex] = useState(
    Math.min(Math.max(0, initialIndex), Math.max(0, items.length - 1)),
  );
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [result, setResult] = useState<PreviewOpenDto | null>(null);
  const [zoom, setZoom] = useState(1);
  const [pan, setPan] = useState({ x: 0, y: 0 });
  const [dragging, setDragging] = useState(false);
  const [isFullscreen, setIsFullscreen] = useState(Boolean(document.fullscreenElement));
  const dragOrigin = useRef<{ x: number; y: number; panX: number; panY: number } | null>(null);
  const modalRef = useRef<HTMLDivElement | null>(null);
  const viewportRef = useRef<HTMLDivElement | null>(null);
  const requestSeq = useRef(0);

  const currentItem = items[index] ?? null;

  const resetTransform = useCallback(() => {
    setZoom(1);
    setPan({ x: 0, y: 0 });
  }, []);

  const loadItem = useCallback(
    async (item: PreviewModalItem | null, idx: number, forceDownload: boolean) => {
      if (!item) return;
      const seq = ++requestSeq.current;
      setLoading(true);
      setError('');
      setResult(null);
      resetTransform();
      try {
        const res = await api.previewOpen(item.target, forceDownload);
        if (seq !== requestSeq.current) return;
        setResult(res);
        setLoading(false);

        if (res.kind === 'loaded' && !isPdfFileName(item.name)) {
          const neighbors: PreviewTargetDto[] = [];
          for (const offset of [-1, 1] as const) {
            const neighbor = items[idx + offset];
            if (neighbor && !isPdfFileName(neighbor.name)) {
              neighbors.push(neighbor.target);
            }
          }
          if (neighbors.length > 0) {
            void api.previewPrefetch(neighbors).catch(() => {});
          }
        }
      } catch (e) {
        if (seq !== requestSeq.current) return;
        setLoading(false);
        setError(errorMessage(e));
      }
    },
    [items, resetTransform],
  );

  useEffect(() => {
    void loadItem(currentItem, index, false);
    return () => {
      void api.previewCancel().catch(() => {});
    };
  }, [currentItem, index, loadItem]);

  useEffect(() => {
    const onFullscreenChange = () => {
      setIsFullscreen(Boolean(document.fullscreenElement));
    };
    document.addEventListener('fullscreenchange', onFullscreenChange);
    return () => document.removeEventListener('fullscreenchange', onFullscreenChange);
  }, []);

  const goPrevious = useCallback(() => {
    setIndex((curr) => getNextPreviewIndex(curr, -1, items.length));
  }, [items.length]);

  const goNext = useCallback(() => {
    setIndex((curr) => getNextPreviewIndex(curr, 1, items.length));
  }, [items.length]);

  const closeModal = useCallback(() => {
    requestSeq.current += 1;
    void api.previewCancel().catch(() => {});
    if (document.fullscreenElement) {
      void document.exitFullscreen().catch(() => {});
    }
    onClose();
  }, [onClose]);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      const target = event.target as HTMLElement | null;
      if (target && (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.isContentEditable)) {
        return;
      }
      if (event.key === 'Escape' || event.code === 'Space') {
        event.preventDefault();
        event.stopPropagation();
        closeModal();
      } else if (event.key === 'ArrowLeft') {
        event.preventDefault();
        goPrevious();
      } else if (event.key === 'ArrowRight') {
        event.preventDefault();
        goNext();
      }
    };
    window.addEventListener('keydown', onKeyDown, true);
    return () => window.removeEventListener('keydown', onKeyDown, true);
  }, [closeModal, goNext, goPrevious]);

  const toggleFullscreen = async () => {
    try {
      if (document.fullscreenElement) {
        await document.exitFullscreen();
      } else if (modalRef.current) {
        await modalRef.current.requestFullscreen();
      }
    } catch {
      // Ignore fullscreen denial
    }
  };

  const toggleDoubleClickZoom = () => {
    if (!result || result.kind !== 'loaded') return;
    const rect = viewportRef.current?.getBoundingClientRect();
    const next = computeActualPixelZoom(
      zoom,
      result.originalWidth,
      result.originalHeight,
      rect?.width ?? 800,
      rect?.height ?? 600,
    );
    setZoom(next);
    if (next <= 1.01) {
      setPan({ x: 0, y: 0 });
    }
  };

  const adjustZoom = (factor: number) => {
    setZoom((prev) => {
      const next = Math.min(10, Math.max(1, Number((prev * factor).toFixed(3))));
      if (next <= 1.01) setPan({ x: 0, y: 0 });
      return next;
    });
  };

  if (!currentItem) return null;

  const isLoadedImage =
    result?.kind === 'loaded' && result.format !== 'pdf';
  const originalSize =
    result?.kind === 'loaded' && result.originalSize != null
      ? result.originalSize
      : currentItem.sizeBytes;
  const resolution =
    result?.kind === 'loaded' && result.originalWidth && result.originalHeight
      ? `${result.originalWidth} × ${result.originalHeight}`
      : null;

  return (
    <div
      ref={modalRef}
      className="preview-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label={currentItem.name}
    >
      <header className="preview-hud">
        <div className="preview-meta">
          <strong className="preview-title" title={currentItem.name}>
            {currentItem.name}
          </strong>
          <div className="preview-subtitle">
            <span>
              {index + 1} / {items.length}
            </span>
            {originalSize != null && <span>• {formatBytes(originalSize)}</span>}
            {resolution && <span>• {resolution}</span>}
          </div>
        </div>

        <div className="preview-controls">
          <button
            type="button"
            disabled={index <= 0}
            onClick={goPrevious}
            title={t('previewPreviousFile')}
            aria-label={t('previewPreviousFile')}
          >
            <ChevronLeft size={16} />
          </button>
          <button
            type="button"
            disabled={index + 1 >= items.length}
            onClick={goNext}
            title={t('previewNextFile')}
            aria-label={t('previewNextFile')}
          >
            <ChevronRight size={16} />
          </button>

          {isLoadedImage && (
            <>
              <button
                type="button"
                disabled={zoom <= 1.01}
                onClick={() => adjustZoom(0.8)}
                title={t('zoomOut')}
                aria-label={t('zoomOut')}
              >
                <ZoomOut size={16} />
              </button>
              <button
                type="button"
                onClick={toggleDoubleClickZoom}
                title={t('toggleZoom')}
              >
                {zoom > 1.05 ? t('fit') : '100%'}
              </button>
              <button
                type="button"
                disabled={zoom >= 9.95}
                onClick={() => adjustZoom(1.25)}
                title={t('zoomIn')}
                aria-label={t('zoomIn')}
              >
                <ZoomIn size={16} />
              </button>
            </>
          )}

          <button
            type="button"
            onClick={() => void toggleFullscreen()}
            title={isFullscreen ? t('exitFullScreen') : t('enterFullScreen')}
            aria-label={isFullscreen ? t('exitFullScreen') : t('enterFullScreen')}
          >
            {isFullscreen ? <Minimize2 size={16} /> : <Maximize2 size={16} />}
          </button>

          {onDownloadOriginal && (
            <button
              type="button"
              className="primary"
              onClick={() => onDownloadOriginal(currentItem)}
            >
              <Download size={15} /> {t('downloadOriginal')}
            </button>
          )}

          <button
            type="button"
            onClick={closeModal}
            title={t('close')}
            aria-label={t('close')}
          >
            <X size={16} />
          </button>
        </div>
      </header>

      <div
        ref={viewportRef}
        className="preview-viewport"
        onWheel={(e) => {
          if (!isLoadedImage) return;
          e.preventDefault();
          const factor = e.deltaY < 0 ? 1.15 : 0.87;
          adjustZoom(factor);
        }}
        onPointerDown={(e) => {
          if (!isLoadedImage || zoom <= 1.01) return;
          setDragging(true);
          dragOrigin.current = { x: e.clientX, y: e.clientY, panX: pan.x, panY: pan.y };
        }}
        onPointerMove={(e) => {
          if (!dragging || !dragOrigin.current) return;
          setPan({
            x: dragOrigin.current.panX + (e.clientX - dragOrigin.current.x),
            y: dragOrigin.current.panY + (e.clientY - dragOrigin.current.y),
          });
        }}
        onPointerUp={() => {
          setDragging(false);
          dragOrigin.current = null;
        }}
        onPointerLeave={() => {
          setDragging(false);
          dragOrigin.current = null;
        }}
      >
        {loading && (
          <div className="preview-status-card" role="status">
            <span className="preview-spinner" aria-hidden="true" />
            <p>{t('loadingPreview')}</p>
          </div>
        )}

        {!loading && error && (
          <div className="preview-status-card" role="alert">
            <p className="error-text">{error}</p>
            <div className="preview-status-actions">
              <button
                type="button"
                className="primary"
                onClick={() => void loadItem(currentItem, index, false)}
              >
                <RotateCw size={15} /> {t('retry')}
              </button>
              {onDownloadOriginal && (
                <button type="button" onClick={() => onDownloadOriginal(currentItem)}>
                  {t('downloadOriginal')}
                </button>
              )}
            </div>
          </div>
        )}

        {!loading && !error && result?.kind === 'needsConfirmation' && (
          <div className="preview-status-card">
            <strong>{currentItem.name}</strong>
            <p className="muted">
              {result.isEvictedPlaceholder
                ? t('previewEvictedConfirm', {
                    size: result.size != null ? formatBytes(result.size) : '—',
                  })
                : t('previewLargeConfirm', {
                    size: result.size != null ? formatBytes(result.size) : '—',
                  })}
            </p>
            <div className="preview-status-actions">
              <button
                type="button"
                className="primary"
                onClick={() => void loadItem(currentItem, index, true)}
              >
                {t('loadPreview')}
              </button>
              {onDownloadOriginal && (
                <button type="button" onClick={() => onDownloadOriginal(currentItem)}>
                  {t('downloadOriginal')}
                </button>
              )}
            </div>
          </div>
        )}

        {!loading && !error && result?.kind === 'loaded' && result.format !== 'pdf' && (
          <img
            src={`data:${result.mimeType};base64,${result.dataBase64}`}
            alt={currentItem.name}
            className="preview-image"
            draggable={false}
            onDoubleClick={toggleDoubleClickZoom}
            style={{
              transform: `translate(${pan.x}px, ${pan.y}px) scale(${zoom})`,
              cursor: zoom > 1.01 ? (dragging ? 'grabbing' : 'grab') : 'zoom-in',
            }}
          />
        )}

        {!loading && !error && result?.kind === 'loaded' && result.format === 'pdf' && (
          <PdfPreviewCanvas
            dataBase64={result.dataBase64}
            language={language}
            onDownloadOriginal={
              onDownloadOriginal ? () => onDownloadOriginal(currentItem) : undefined
            }
          />
        )}
      </div>
    </div>
  );
}
