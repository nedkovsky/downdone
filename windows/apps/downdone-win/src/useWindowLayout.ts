import { useEffect, useRef, useState } from 'react';
import {
  currentMonitor,
  getCurrentWindow,
  LogicalSize,
  PhysicalPosition,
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

  const [inner, outer, position] = await Promise.all([
    appWindow.innerSize(),
    appWindow.outerSize(),
    appWindow.outerPosition(),
  ]);
  const { workArea, scaleFactor } = monitor;
  const requested = size.toPhysical(scaleFactor);
  const frameWidth = outer.width - inner.width;
  const frameHeight = outer.height - inner.height;
  const width = Math.min(Math.round(requested.width), workArea.size.width - frameWidth);
  const height = Math.min(Math.round(requested.height), workArea.size.height - frameHeight);

  await appWindow.setSize(new LogicalSize(width / scaleFactor, height / scaleFactor));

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
        if (maximized) await appWindow.unmaximize();
        const [size, scaleFactor] = await Promise.all([
          appWindow.innerSize(),
          appWindow.scaleFactor(),
        ]);
        normalWindow.current = { size: size.toLogical(scaleFactor), maximized };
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
