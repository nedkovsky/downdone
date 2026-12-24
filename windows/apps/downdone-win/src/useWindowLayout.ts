import { useEffect, useRef, useState } from 'react';
import {
  currentMonitor,
  getCurrentWindow,
  LogicalSize,
  PhysicalPosition,
  PhysicalSize,
  type Window as TauriWindow,
} from '@tauri-apps/api/window';

const miniLayout = '(width < 740px)';
const miniSize = new LogicalSize(400, 440);
const defaultSize = new LogicalSize(920, 600);

async function resizeWindow(appWindow: TauriWindow, size: LogicalSize) {
  const monitor = await currentMonitor();
  if (!monitor) {
    await appWindow.setSize(size);
    return;
  }

  const [inner, outer, position, windowScale] = await Promise.all([
    appWindow.innerSize(),
    appWindow.outerSize(),
    appWindow.outerPosition(),
    appWindow.scaleFactor(),
  ]);
  const { workArea } = monitor;
  const requested = size.toPhysical(windowScale);
  const frameWidth = Math.max(0, Math.min(outer.width - inner.width, Math.round(64 * windowScale)));
  const frameHeight = Math.max(0, Math.min(outer.height - inner.height, Math.round(96 * windowScale)));
  const maxWidth = Math.max(Math.round(320 * windowScale), workArea.size.width - frameWidth);
  const maxHeight = Math.max(Math.round(320 * windowScale), workArea.size.height - frameHeight);
  const width = Math.min(Math.round(requested.width), maxWidth);
  const height = Math.min(Math.round(requested.height), maxHeight);

  await appWindow.setSize(new PhysicalSize(width, height));

  const { x: left, y: top } = workArea.position;
  const right = left + workArea.size.width;
  const bottom = top + workArea.size.height;
  const x = Math.max(left, Math.min(position.x, right - width - frameWidth));
  const y = Math.max(top, Math.min(position.y, bottom - height - frameHeight));
  if (x !== position.x || y !== position.y) {
    await appWindow.setPosition(new PhysicalPosition(x, y));
  }
}

export function useWindowLayout(onError: (error: unknown) => void) {
  const [mini, setMini] = useState(() => window.matchMedia(miniLayout).matches);
  const normalWindow = useRef<{ size: LogicalSize; maximized: boolean } | null>(null);
  const resizing = useRef(false);

  useEffect(() => {
    const query = window.matchMedia(miniLayout);
    const sync = () => setMini(query.matches);
    sync();
    query.addEventListener('change', sync);
    return () => query.removeEventListener('change', sync);
  }, []);

  async function toggleMini() {
    if (resizing.current) return;
    resizing.current = true;
    try {
      const appWindow = getCurrentWindow();
      if (window.matchMedia(miniLayout).matches) {
        const saved = normalWindow.current;
        await resizeWindow(appWindow, saved?.size ?? defaultSize);
        if (saved?.maximized) await appWindow.maximize();
        normalWindow.current = null;
      } else {
        const maximized = await appWindow.isMaximized();
        if (maximized) {
          await appWindow.unmaximize();
          // Let Windows finish SW_RESTORE before reading frame metrics or resizing.
          await new Promise((resolve) => window.setTimeout(resolve, 60));
          normalWindow.current = { size: defaultSize, maximized: true };
        } else {
          const [size, scaleFactor] = await Promise.all([
            appWindow.innerSize(),
            appWindow.scaleFactor(),
          ]);
          normalWindow.current = { size: size.toLogical(scaleFactor), maximized: false };
        }
        await resizeWindow(appWindow, miniSize);
      }
    } catch (error) {
      onError(error);
    } finally {
      resizing.current = false;
    }
  }

  return { mini, toggleMini };
}
