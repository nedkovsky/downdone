export const PREVIEW_IMAGE_EXTENSIONS = new Set([
  'jpg',
  'jpeg',
  'jpe',
  'jfif',
  'png',
  'webp',
  'gif',
  'heic',
  'heif',
  'hif',
  'tif',
  'tiff',
]);

export const PREVIEW_RAW_EXTENSIONS = new Set([
  'cr2',
  'cr3',
  'nef',
  'arw',
  'dng',
  'raf',
  'rw2',
  'orf',
  'pef',
  'srw',
  'sr2',
]);

export const PREVIEW_PDF_EXTENSIONS = new Set(['pdf']);

export function getFileExtension(name: string): string {
  const dot = name.lastIndexOf('.');
  if (dot <= 0 || dot === name.length - 1) return '';
  return name.slice(dot + 1).toLowerCase();
}

export function isPreviewableName(name: string): boolean {
  const ext = getFileExtension(name);
  return (
    PREVIEW_IMAGE_EXTENSIONS.has(ext) ||
    PREVIEW_RAW_EXTENSIONS.has(ext) ||
    PREVIEW_PDF_EXTENSIONS.has(ext)
  );
}

export function isPdfFileName(name: string): boolean {
  return PREVIEW_PDF_EXTENSIONS.has(getFileExtension(name));
}

export function buildPreviewQueue<T>(
  visibleItems: readonly T[],
  isDirectory: (item: T) => boolean,
  getName: (item: T) => string,
): T[] {
  return visibleItems.filter((item) => !isDirectory(item) && isPreviewableName(getName(item)));
}

export function getNextPreviewIndex(
  currentIndex: number,
  delta: -1 | 1,
  total: number,
): number {
  if (total <= 0) return -1;
  const next = currentIndex + delta;
  if (next < 0) return 0;
  if (next >= total) return total - 1;
  return next;
}

export function computeActualPixelZoom(
  currentZoom: number,
  originalWidth: number | null,
  originalHeight: number | null,
  viewportWidth: number,
  viewportHeight: number,
): number {
  if (currentZoom > 1.05) return 1.0;
  if (!originalWidth || !originalHeight || originalWidth <= 0 || originalHeight <= 0) {
    return 2.0;
  }
  const usableW = Math.max(120, viewportWidth - 32);
  const usableH = Math.max(120, viewportHeight - 32);
  const fitRatio = Math.min(usableW / originalWidth, usableH / originalHeight, 1.0);
  if (fitRatio <= 0) return 2.0;
  return Math.min(10.0, Math.max(2.0, 1.0 / fitRatio));
}

export function base64ToUint8Array(base64: string): Uint8Array<ArrayBuffer> {
  const binary = atob(base64);
  const bytes = new Uint8Array(new ArrayBuffer(binary.length));
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}
