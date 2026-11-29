import { useEffect, useRef, useState } from 'react';
import { getVersion } from '@tauri-apps/api/app';
import { check } from '@tauri-apps/plugin-updater';
import { api } from '../api/tauri';
import { hasActiveTransfers, initialUpdateState, UpdateController } from './controller';
import type { UpdateState } from './controller';

export interface AppUpdater {
  state: UpdateState;
  check: () => void;
  install: () => void;
}
export function useAppUpdater(automatic: boolean, settingsLoaded: boolean, componentDownloading: boolean): AppUpdater {
  const [state, setState] = useState(initialUpdateState);
  const controller = useRef<UpdateController | null>(null);
  const componentsBusy = useRef(componentDownloading);
  componentsBusy.current = componentDownloading;
  useEffect(() => {
    const updater = new UpdateController(
      () => check({ timeout: 15_000 }),
      async () => {
        const [jobs, lan] = await Promise.all([api.listDownloads(), api.lanGetState()]);
        return hasActiveTransfers(jobs, lan, componentsBusy.current);
      },
      setState,
    );
    controller.current = updater;
    void getVersion().then(version => updater.setCurrentVersion(version)).catch(() => {});
    return () => { updater.dispose(); controller.current = null; };
  }, []);
  useEffect(() => {
    // Wait for saved preferences rather than checking with a temporary default.
    if (!settingsLoaded || !automatic) return;
    const initial = window.setTimeout(() => { void controller.current?.check(); }, 3_000);
    const recurring = window.setInterval(() => { void controller.current?.check(); }, 24 * 60 * 60 * 1_000);
    return () => { clearTimeout(initial); clearInterval(recurring); };
  }, [automatic, settingsLoaded]);
  return { state, check: () => { void controller.current?.check(); }, install: () => { void controller.current?.install(); } };
}
