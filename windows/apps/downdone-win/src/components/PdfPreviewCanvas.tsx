import { useCallback, useEffect, useRef, useState } from 'react';
import { ChevronDown, ChevronUp, ZoomIn, ZoomOut } from 'lucide-react';
import { resolveLanguage } from '../i18n/translations';
import type { Language } from '../types/ipc';
import { base64ToUint8Array } from '../utils/preview';

interface PdfDocumentHandle {
  numPages: number;
  getPage(pageNumber: number): Promise<PdfPageHandle>;
  destroy(): Promise<void>;
}

interface PdfPageHandle {
  getViewport(params: { scale: number }): { width: number; height: number };
  render(params: {
    canvas: HTMLCanvasElement;
    canvasContext?: CanvasRenderingContext2D;
    viewport: { width: number; height: number };
  }): { promise: Promise<void>; cancel(): void };
}

export function PdfPreviewCanvas({
  dataBase64,
  language,
  onDownloadOriginal,
}: {
  dataBase64: string;
  language: Language;
  onDownloadOriginal?: () => void;
}) {
  const ru = resolveLanguage(language) === 'ru';
  const [doc, setDoc] = useState<PdfDocumentHandle | null>(null);
  const [pageNumber, setPageNumber] = useState(1);
  const [numPages, setNumPages] = useState(1);
  const [scale, setScale] = useState<number | null>(null); // null => fit width
  const [effectiveScale, setEffectiveScale] = useState(1);
  const [loadingDoc, setLoadingDoc] = useState(true);
  const [pdfError, setPdfError] = useState('');
  const [passwordLocked, setPasswordLocked] = useState(false);

  const scrollWrapRef = useRef<HTMLDivElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const renderTaskRef = useRef<{ cancel(): void } | null>(null);

  useEffect(() => {
    let active = true;
    let loadedDoc: PdfDocumentHandle | null = null;
    setLoadingDoc(true);
    setPdfError('');
    setPasswordLocked(false);
    setDoc(null);
    setPageNumber(1);
    setNumPages(1);
    setScale(null);

    async function loadDocument() {
      try {
        const [pdfjs, workerMod] = await Promise.all([
          import('pdfjs-dist'),
          import('pdfjs-dist/build/pdf.worker.min.mjs?url'),
        ]);
        if (!active) return;
        pdfjs.GlobalWorkerOptions.workerSrc = workerMod.default;
        const task = pdfjs.getDocument({
          data: base64ToUint8Array(dataBase64),
          disableAutoFetch: true,
          disableStream: true,
          disableRange: true,
          enableXfa: false,
          maxImageSize: 64_000_000,
          useWorkerFetch: false,
        });
        const parsed = (await task.promise) as unknown as PdfDocumentHandle;
        if (!active) {
          void parsed.destroy().catch(() => {});
          return;
        }
        loadedDoc = parsed;
        setNumPages(Math.max(1, parsed.numPages));
        setDoc(parsed);
        setLoadingDoc(false);
      } catch (err) {
        if (!active) return;
        setLoadingDoc(false);
        const name =
          typeof err === 'object' && err !== null && 'name' in err
            ? String((err as { name: unknown }).name)
            : '';
        if (name === 'PasswordException') {
          setPasswordLocked(true);
          setPdfError(
            ru
              ? 'Этот PDF-документ защищён паролем.'
              : 'This PDF document is password-protected.',
          );
        } else {
          setPdfError(
            ru
              ? 'Не удалось открыть PDF-документ. Файл может быть повреждён.'
              : 'Could not open the PDF document. It may be corrupted.',
          );
        }
      }
    }

    void loadDocument();
    return () => {
      active = false;
      renderTaskRef.current?.cancel();
      if (loadedDoc) {
        void loadedDoc.destroy().catch(() => {});
      }
    };
  }, [dataBase64, ru]);

  const renderPage = useCallback(async () => {
    if (!doc || !canvasRef.current) return;
    renderTaskRef.current?.cancel();
    try {
      const page = await doc.getPage(pageNumber);
      const baseViewport = page.getViewport({ scale: 1 });
      const availableW = Math.max(240, (scrollWrapRef.current?.clientWidth ?? 800) - 40);
      const computedScale =
        scale != null ? scale : Math.min(2.5, Math.max(0.4, availableW / baseViewport.width));
      setEffectiveScale(computedScale);

      const dpr = Math.min(window.devicePixelRatio || 1, 2.5);
      const viewport = page.getViewport({ scale: computedScale });
      const canvas = canvasRef.current;
      if (!canvas) return;
      canvas.width = Math.max(1, Math.floor(viewport.width * dpr));
      canvas.height = Math.max(1, Math.floor(viewport.height * dpr));
      canvas.style.width = `${Math.floor(viewport.width)}px`;
      canvas.style.height = `${Math.floor(viewport.height)}px`;

      const ctx = canvas.getContext('2d');
      if (!ctx) return;
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);

      const task = page.render({ canvas, canvasContext: ctx, viewport });
      renderTaskRef.current = task;
      await task.promise;
    } catch (err) {
      const name =
        typeof err === 'object' && err !== null && 'name' in err
          ? String((err as { name: unknown }).name)
          : '';
      if (name !== 'RenderingCancelledException') {
        setPdfError(
          ru
            ? 'Ошибка отображения страницы PDF.'
            : 'Could not render PDF page.',
        );
      }
    }
  }, [doc, pageNumber, ru, scale]);

  useEffect(() => {
    void renderPage();
  }, [renderPage]);

  useEffect(() => {
    if (!doc) return;
    const onResize = () => {
      if (scale === null) void renderPage();
    };
    window.addEventListener('resize', onResize);
    return () => window.removeEventListener('resize', onResize);
  }, [doc, renderPage, scale]);

  if (loadingDoc) {
    return (
      <div className="preview-status-card" role="status">
        <span className="preview-spinner" aria-hidden="true" />
        <p>{ru ? 'Открытие PDF…' : 'Opening PDF…'}</p>
      </div>
    );
  }

  if (pdfError) {
    return (
      <div className="preview-status-card" role="alert">
        <p className={passwordLocked ? '' : 'error-text'}>{pdfError}</p>
        {onDownloadOriginal && (
          <button type="button" className="primary" onClick={onDownloadOriginal}>
            {ru ? 'Скачать оригинал' : 'Download Original'}
          </button>
        )}
      </div>
    );
  }

  return (
    <div className="preview-pdf-shell">
      <div
        ref={scrollWrapRef}
        className="preview-pdf-scroll"
        onDoubleClick={() => {
          setScale((curr) => (curr === null ? 1.5 : null));
        }}
      >
        <canvas ref={canvasRef} className="preview-pdf-canvas" />
      </div>

      <footer className="preview-pdf-toolbar">
        <div className="preview-pdf-group">
          <button
            type="button"
            disabled={pageNumber <= 1}
            onClick={() => setPageNumber((p) => Math.max(1, p - 1))}
            title={ru ? 'Предыдущая страница' : 'Previous page'}
            aria-label={ru ? 'Предыдущая страница' : 'Previous page'}
          >
            <ChevronUp size={15} />
          </button>
          <span className="preview-pdf-page-label">
            {ru ? `Стр. ${pageNumber} / ${numPages}` : `Page ${pageNumber} / ${numPages}`}
          </span>
          <button
            type="button"
            disabled={pageNumber >= numPages}
            onClick={() => setPageNumber((p) => Math.min(numPages, p + 1))}
            title={ru ? 'Следующая страница' : 'Next page'}
            aria-label={ru ? 'Следующая страница' : 'Next page'}
          >
            <ChevronDown size={15} />
          </button>
        </div>

        <div className="preview-pdf-group">
          <button
            type="button"
            disabled={effectiveScale <= 0.35}
            onClick={() => setScale(Math.max(0.3, Number((effectiveScale * 0.85).toFixed(2))))}
            title={ru ? 'Уменьшить' : 'Zoom out'}
            aria-label={ru ? 'Уменьшить' : 'Zoom out'}
          >
            <ZoomOut size={15} />
          </button>
          <button
            type="button"
            onClick={() => setScale((curr) => (curr === null ? 1.0 : null))}
          >
            {scale === null
              ? ru
                ? 'По ширине'
                : 'Fit'
              : `${Math.round(effectiveScale * 100)}%`}
          </button>
          <button
            type="button"
            disabled={effectiveScale >= 4.0}
            onClick={() => setScale(Math.min(4.0, Number((effectiveScale * 1.2).toFixed(2))))}
            title={ru ? 'Увеличить' : 'Zoom in'}
            aria-label={ru ? 'Увеличить' : 'Zoom in'}
          >
            <ZoomIn size={15} />
          </button>
        </div>
      </footer>
    </div>
  );
}
