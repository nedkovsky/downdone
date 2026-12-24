import { useEffect, useRef, useState } from 'react';
import { getVersion } from '@tauri-apps/api/app';
import { check } from '@tauri-apps/plugin-updater';
import { api } from '../api/tauri';
import { hasActiveTransfers, initialUpdateState, UpdateController } from './controller';
import type { UpdateState } from './controller';

export const BACKGROUND_CHECK_INTERVAL_MS = 2 * 60 * 60 * 1_000;
export const WAKE_OR_FOCUS_MIN_INTERVAL_MS = 30 * 60 * 1_000;
export const WALL_CLOCK_POLL_MS = 5 * 60 * 1_000;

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
    let onlineTimer: number | undefined;
    const initial = window.setTimeout(() => { void controller.current?.check({ silent: true }); }, 3_000);
    // Poll wall-clock elapsed time so checks catch up immediately after system sleep.
    const recurring = window.setInterval(() => {
      void controller.current?.checkIfDue(BACKGROUND_CHECK_INTERVAL_MS, { silent: true });
    }, WALL_CLOCK_POLL_MS);
    const onFocusOrVisible = () => {
      if (document.visibilityState !== 'visible') return;
      void controller.current?.checkIfDue(WAKE_OR_FOCUS_MIN_INTERVAL_MS, { silent: true });
    };
    const onOnline = () => {
      if (onlineTimer !== undefined) clearTimeout(onlineTimer);
      onlineTimer = window.setTimeout(() => {
        onlineTimer = undefined;
        void controller.current?.checkIfDue(WAKE_OR_FOCUS_MIN_INTERVAL_MS, { silent: true });
      }, 2_000);
    };
    window.addEventListener('focus', onFocusOrVisible);
    document.addEventListener('visibilitychange', onFocusOrVisible);
    window.addEventListener('online', onOnline);
    return () => {
      clearTimeout(initial);
      clearInterval(recurring);
      if (onlineTimer !== undefined) clearTimeout(onlineTimer);
      window.removeEventListener('focus', onFocusOrVisible);
      document.removeEventListener('visibilitychange', onFocusOrVisible);
      window.removeEventListener('online', onOnline);
    };
  }, [automatic, settingsLoaded]);
  return { state, check: () => { void controller.current?.check(); }, install: () => { void controller.current?.install(); } };
}
