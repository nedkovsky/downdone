import { getSpaceJobs, subscribeSpaceJobs, spaceSessionBusy } from './p2p/spaceDownloads';
import { useSyncExternalStore, useMemo, useCallback, useEffect, useRef, useState } from 'react';
import { getCurrentWebview } from '@tauri-apps/api/webview';
import { useAppUpdater } from './updates/useAppUpdater';
import { useWindowLayout } from './useWindowLayout';
import { api } from './api/tauri';
import { HeaderBar } from './components/HeaderBar';
import { DownloadBottomBar } from './components/DownloadBottomBar';
import { AddYandexModal } from './components/AddYandexModal';
import { AddCloudOAuthModal } from './components/AddCloudOAuthModal';
import { RenameAccountModal, errorMessage } from './components/RenameAccountModal';
import { ConfirmModal } from './components/ConfirmModal';
import { ConflictModal } from './components/ConflictModal';
import { LinkDownloadModal } from './components/LinkDownloadModal';
import { TorrentModal } from './components/TorrentModal';
import { LanIncomingBanner, LanReceivedBanner } from './components/LanIncomingBanner';
import { BentoHomeView } from './views/BentoHomeView';
import { StoragesView } from './views/StoragesView';
import { AddStorageView } from './views/AddStorageView';
import { StorageBrowserView } from './views/StorageBrowserView';
import { DownloadsView } from './views/DownloadsView';
import { ShareView } from './views/ShareView';
import { SettingsView } from './views/SettingsView';
import { Moon, Power } from 'lucide-react';
import { createOpenTargetPump } from './utils/openTargetPump';
import {
  evaluatePostDownloadTransition,
  isJobOngoing,
  isP2pReceiverOngoing,
  resolvePostDownloadAction,
} from './utils/postDownloadPower';
import type { PostDownloadActionKind } from './utils/postDownloadPower';
import { createTranslator, resolveLanguage } from './i18n/translations';
import { P2pReceiverSession, P2pSenderSession } from './p2p/session';
import type { P2pSessionSnapshot } from './p2p/session';
import { DEFAULT_P2P_CONNECTIVITY_SETTINGS, DEFAULT_SETTINGS, DEFAULT_TORRENT_SETTINGS } from './types/ipc';
import type {
  AccountDto,
  AppSettings,
  CloudProvider,
  ComponentDownloadProgressDto,
  ComponentStatusDto,
  ComponentUpdateOfferDto,
  DownloadJobDto,
  LanSnapshot,
  PendingOpenTargetDto,
} from './types/ipc';

const defaults: AppSettings = {
  ...DEFAULT_SETTINGS,
  torrentSettings: { ...DEFAULT_TORRENT_SETTINGS },
};

function normalizeSettings(raw: AppSettings): AppSettings {
  return {
    ...defaults,
    ...raw,
    torrentSettings: {
      ...DEFAULT_TORRENT_SETTINGS,
      ...(raw.torrentSettings ?? {}),
    },
    p2pConnectivity: {
      ...DEFAULT_P2P_CONNECTIVITY_SETTINGS,
      ...(raw.p2pConnectivity ?? {}),
    },
    customComponentPaths: raw.customComponentPaths ?? {},
  };
}

type Route =
  | {
      name:
        | 'home'
        | 'storages'
        | 'addStorage'
        | 'activeDownloads'
        | 'completedDownloads'
        | 'share';
    }
  | { name: 'settings'; focusSection?: 'p2p' }
  | { name: 'storage'; accountId: string; initialPath?: string };

type AppModal =
  | null
  | { kind: 'yandex' }
  | { kind: 'cloud'; provider: CloudProvider; account?: AccountDto }
  | { kind: 'rename'; account: AccountDto }
  | { kind: 'delete'; account: AccountDto }
  | { kind: 'history' }
  | { kind: 'link'; initialUrl?: string | null }
  | { kind: 'torrent'; torrentPath?: string | null; magnetUri?: string | null };

export default function App() {
  const [settings, setSettings] = useState<AppSettings>(defaults);
  const [settingsLoaded, setSettingsLoaded] = useState(false);
  const [lan, setLan] = useState<LanSnapshot | null>(null);
  const [accounts, setAccounts] = useState<AccountDto[]>([]);
  const [connectingICloud, setConnectingICloud] = useState(false);
  const [components, setComponents] = useState<ComponentStatusDto[]>([]);
  const [nativeJobs, setJobs] = useState<DownloadJobDto[]>([]);
  const spaceJobs = useSyncExternalStore(subscribeSpaceJobs, getSpaceJobs);
  const jobs = useMemo(() => [...spaceJobs, ...nativeJobs], [spaceJobs, nativeJobs]);
  const keepSpaceOpen = spaceSessionBusy() || spaceJobs.some(job => job.canCancel);
  const [componentProgress, setComponentProgress] = useState<
    Record<string, ComponentDownloadProgressDto>
  >({});
  const [componentDownloading, setComponentDownloading] = useState(false);
  const [componentUpdates, setComponentUpdates] = useState<ComponentUpdateOfferDto[]>([]);
  const [checkingComponentUpdates, setCheckingComponentUpdates] = useState(false);
  const [componentUpdatesStatus, setComponentUpdatesStatus] = useState<string | null>(null);
  const [sleepAfterDownloads, setSleepAfterDownloads] = useState(false);
  const [pendingPostAction, setPendingPostAction] = useState<{
    kind: PostDownloadActionKind;
    secondsRemaining: number;
  } | null>(null);
  const [jobsLoaded, setJobsLoaded] = useState(false);
  const postEvalRef = useRef<{
    initialized: boolean;
    wasOngoing: boolean;
    completedJobIds: Set<string>;
    p2pReceiverStatus: string | null;
    batchHadCompletion: boolean;
  }>({
    initialized: false,
    wasOngoing: false,
    completedJobIds: new Set(),
    p2pReceiverStatus: null,
    batchHadCompletion: false,
  });
  const pendingPostActionRef = useRef(pendingPostAction);
  pendingPostActionRef.current = pendingPostAction;
  const executePostActionRef = useRef<((kind: PostDownloadActionKind) => Promise<void>) | null>(null);
  const [history, setHistory] = useState<Route[]>([{ name: 'home' }]);
  // A pending invitation stays out of route history and persistent settings.
  const [spaceInvite, setSpaceInvite] = useState<string | null>(null);
  const [toast, setToast] = useState('');
  const [modal, setModal] = useState<AppModal>(null);
  const [showTorrentAssocPrompt, setShowTorrentAssocPrompt] = useState(false);
  const [registeringTorrentAssoc, setRegisteringTorrentAssoc] = useState(false);
  const [showClosePrompt, setShowClosePrompt] = useState(false);
  const [rememberCloseChoice, setRememberCloseChoice] = useState(false);
  const assocCheckedRef = useRef(false);
  const modalRef = useRef<AppModal>(modal);
  modalRef.current = modal;
  const applyingTargetRef = useRef(false);
  const listenerReadyRef = useRef(false);
  const openTargetPumpRef = useRef<(() => Promise<void>) | null>(null);
  if (!openTargetPumpRef.current) {
    openTargetPumpRef.current = createOpenTargetPump(
      () => api.takePendingOpenTarget(),
      (target: PendingOpenTargetDto) => {
        if (import.meta.env.DEV && target.kind === 'spaceInvite') {
          applyingTargetRef.current = true;
          setSpaceInvite(target.value);
          setHistory((h) => h.at(-1)?.name === 'share' ? h : [...h, { name: 'share' }]);
        } else if (target.kind === 'torrentFile') {
          applyingTargetRef.current = true;
          setModal({ kind: 'torrent', torrentPath: target.value });
        } else if (target.kind === 'p2pShare' || target.kind === 'link') {
          applyingTargetRef.current = true;
          setModal({ kind: 'link', initialUrl: target.value });
        }
      },
      () => modalRef.current === null && !applyingTargetRef.current,
    );
  }
  const languageRef = useRef(settings.language);
  languageRef.current = settings.language;
  const [conflict, setConflict] = useState<{
    paths: string[];
    description?: string;
    resolve: (v: 'cancel' | 'skip' | 'replace') => void;
  } | null>(null);

  // Drag & drop + staged share paths + persistent P2P sessions
  const [isDragOver, setIsDragOver] = useState(false);
  const [stagedSharePaths, setStagedSharePaths] = useState<string[]>([]);
  const lanWorkspaceUpdate = useRef(Promise.resolve());
  const [p2pSenderSnap, setP2pSenderSnap] = useState<P2pSessionSnapshot | null>(null);
  const [lastP2pSendPaths, setLastP2pSendPaths] = useState<string[]>([]);
  const [lastP2pSendDurationHours, setLastP2pSendDurationHours] = useState<number | null>(null);
  const [p2pReceiverSnap, setP2pReceiverSnap] = useState<P2pSessionSnapshot | null>(null);
  const p2pSenderRef = useRef<P2pSenderSession | null>(null);
  const p2pReceiverRef = useRef<P2pReceiverSession | null>(null);

  const updater = useAppUpdater(
    settings.automaticallyCheckForUpdates,
    settingsLoaded,
    componentDownloading,
  );

  useEffect(() => {
    if (!settingsLoaded) return;
    const timer = window.setTimeout(() => {
      void api
        .checkComponentUpdates(false)
        .then((res) => {
          if (res.checked) {
            setComponentUpdates(res.offers);
          }
        })
        .catch(() => {});
    }, 5000);
    return () => window.clearTimeout(timer);
  }, [settingsLoaded]);

  const checkComponentUpdates = async () => {
    if (checkingComponentUpdates || componentDownloading) return;
    setCheckingComponentUpdates(true);
    setComponentUpdatesStatus(null);
    try {
      const res = await api.checkComponentUpdates(true);
      setComponentUpdates(res.offers);
      if (res.error) {
        setComponentUpdatesStatus(res.error);
      } else if (res.offers.length === 0) {
        setComponentUpdatesStatus(t('allComponentsUpToDate'));
      }
    } catch (e) {
      notify(e);
    } finally {
      setCheckingComponentUpdates(false);
    }
  };

  const updateSingleComponent = async (id: string) => {
    await downloadComponents(async () => {
      await api.updateComponent(id);
      setComponentUpdates((prev) =>
        prev.filter((o) => o.id !== id && !((id === 'ffmpeg' || id === 'ffprobe') && (o.id === 'ffmpeg' || o.id === 'ffprobe'))),
      );
    });
  };

  const updateAllComponents = async () => {
    await downloadComponents(async () => {
      await api.updateAllComponents();
      setComponentUpdates([]);
      setComponentUpdatesStatus(t('allComponentsUpToDate'));
    });
  };

  const route = history[history.length - 1];
  const routeNameRef = useRef(route.name);
  routeNameRef.current = route.name;

  const t = createTranslator(settings.language);
  const ru = resolveLanguage(settings.language) === 'ru';

  const go = useCallback((r: Route) => {
    setHistory((h) => [...h, r]);
  }, []);

  const back = useCallback(() => {
    setHistory((h) => (h.length > 1 ? h.slice(0, -1) : h));
  }, []);

  const notify = useCallback((e: unknown) => {
    setToast(errorMessage(e));
  }, []);

  useEffect(() => {
    const sharing = route.name === 'share';
    const browsing = sharing || route.name === 'home';
    let disposed = false;
    // Apply the route changes in order so leaving Share stops any pending phone pairing.
    lanWorkspaceUpdate.current = lanWorkspaceUpdate.current.then(async () => {
      if (disposed) return;
      await api.lanSetBrowsing(browsing, sharing).catch((error) => {
        if (!disposed) notify(error);
      });
    });
    return () => { disposed = true; };
  }, [route.name, notify]);

  const { mini, toggleMini } = useWindowLayout(notify);

  const refresh = useCallback(async () => {
    const results = await Promise.allSettled([
      api.listAccounts(),
      api.listComponents(),
      api.listDownloads(),
      api.getSettings(),
    ]);
    if (results[0].status === 'fulfilled') setAccounts(results[0].value);
    if (results[1].status === 'fulfilled') setComponents(results[1].value);
    if (results[2].status === 'fulfilled') setJobs(results[2].value);
    if (results[3].status === 'fulfilled') {
      setSettings(normalizeSettings(results[3].value));
      setSettingsLoaded(true);
    }
  }, []);

  const run = useCallback(
    (action: () => Promise<unknown>) => {
      void (async () => {
        try {
          await action();
          await refresh();
        } catch (e) {
          notify(e);
          await refresh();
        }
      })();
    },
    [notify, refresh],
  );

  const downloadComponents = useCallback(
    async (action: () => Promise<unknown>) => {
      setComponentDownloading(true);
      setComponentProgress({});
      try {
        await action();
      } catch (e) {
        notify(e);
      } finally {
        try {
          setComponents(await api.listComponents());
        } catch (e) {
          notify(e);
        }
        setComponentDownloading(false);
      }
    },
    [notify],
  );

  // LAN events
  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    void api
      .onLanEvent(setLan)
      .then((fn) => {
        if (disposed) fn();
        else {
          unlisten = fn;
          void api.lanGetState().then(setLan).catch(notify);
        }
      })
      .catch(notify);
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, [notify]);

  // Component download progress events
  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    void api
      .onComponentsProgress((event) => {
        setComponentProgress((current) => ({ ...current, [event.id]: event }));
        if (event.stage === 'done') {
          void api.listComponents().then(setComponents).catch(notify);
        }
      })
      .then((fn) => {
        if (disposed) fn();
        else unlisten = fn;
      })
      .catch(notify);
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, [notify]);

  // Built-in browser download started -> transition user cleanly to active queue
  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    void api
      .onBrowserDownloadStarted((event) => {
        const t = createTranslator(languageRef.current);
        setToast(`${t('browserDownloadStarted')}: ${event.fileName}`);
        setHistory((h) => {
          const last = h[h.length - 1];
          if (last && last.name === 'activeDownloads') return h;
          return [...h, { name: 'activeDownloads' }];
        });
      })
      .then((fn) => {
        if (disposed) fn();
        else unlisten = fn;
      })
      .catch(() => {});
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, []);

  // Downloads events + initial refresh
  useEffect(() => {
    void refresh();
    let disposed = false;
    let unlisten: (() => void) | undefined;
    let snapshotBuf: DownloadJobDto[] = [];
    void api
      .onDownloadsEvent((event) => {
        if (event.kind === 'snapshot' && event.job) {
          snapshotBuf.push(event.job);
        } else if (event.kind === 'snapshotComplete') {
          const next = snapshotBuf;
          snapshotBuf = [];
          setJobs(next);
          setJobsLoaded(true);
        } else if (event.job) {
          const job = event.job;
          setJobs((current) =>
            current.some((j) => j.id === job.id)
              ? current.map((j) => (j.id === job.id ? job : j))
              : [...current, job],
          );
          setJobsLoaded(true);
        } else {
          void api
            .listDownloads()
            .then((list) => {
              setJobs(list);
              setJobsLoaded(true);
            })
            .catch(notify);
        }
      })
      .then((fn) => {
        if (disposed) fn();
        else unlisten = fn;
      })
      .catch(notify);
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, [notify, refresh]);

  const hasOngoingDownloads =
    jobs.some(isJobOngoing) || isP2pReceiverOngoing(p2pReceiverSnap);

  // Hold manual sleep lock when one-shot sleepAfterDownloads is armed during active downloads.
  useEffect(() => {
    const shouldHold = sleepAfterDownloads && hasOngoingDownloads && pendingPostAction === null;
    void api.setNoSleep(shouldHold).catch(() => {});
  }, [sleepAfterDownloads, hasOngoingDownloads, pendingPostAction]);

  const executePostAction = useCallback(
    async (kind: PostDownloadActionKind) => {
      setPendingPostAction(null);
      if (kind === 'sleep' || kind === 'sleepAndQuit') {
        setSleepAfterDownloads(false);
        await api.setNoSleep(false).catch(() => {});
      }
      try {
        if (kind === 'sleep') {
          await api.sleepComputer();
        } else if (kind === 'quit') {
          await api.quitApp();
        } else {
          await api.sleepComputer();
          await api.quitApp();
        }
      } catch (e) {
        notify(e);
      }
    },
    [notify],
  );
  executePostActionRef.current = executePostAction;

  // Evaluate post-download transitions (sleep / quit) safely.
  useEffect(() => {
    if (!jobsLoaded && jobs.length === 0) return;
    const completedJobIds = new Set(
      jobs.filter((job) => job.status === 'completed').map((job) => job.id),
    );
    const evalState = postEvalRef.current;
    const result = evaluatePostDownloadTransition({
      initialized: evalState.initialized,
      wasOngoing: evalState.wasOngoing,
      isOngoing: hasOngoingDownloads,
      prevCompletedJobIds: evalState.completedJobIds,
      completedJobIds,
      prevP2pReceiverStatus: evalState.p2pReceiverStatus,
      p2pReceiverStatus: p2pReceiverSnap?.status ?? null,
      batchHadCompletion: evalState.batchHadCompletion,
      sleepAfterDownloads,
      quitAfterDownloads: settings.quitAfterDownloads,
      hasPendingAction: pendingPostActionRef.current !== null,
    });
    postEvalRef.current = {
      initialized: result.initialized,
      wasOngoing: hasOngoingDownloads,
      completedJobIds: result.nextCompletedJobIds,
      p2pReceiverStatus: result.nextP2pReceiverStatus,
      batchHadCompletion: result.batchHadCompletion,
    };
    if (result.cancelPending) {
      setPendingPostAction(null);
    } else if (result.triggerAction) {
      setPendingPostAction({ kind: result.triggerAction, secondsRemaining: 15 });
    }
  }, [
    jobs,
    jobsLoaded,
    hasOngoingDownloads,
    p2pReceiverSnap?.status,
    sleepAfterDownloads,
    settings.quitAfterDownloads,
  ]);

  // Reconcile an active countdown when toggles change.
  useEffect(() => {
    setPendingPostAction((current) => {
      if (!current) return null;
      const desired = resolvePostDownloadAction(
        sleepAfterDownloads,
        settings.quitAfterDownloads,
      );
      if (!desired) return null;
      return desired === current.kind ? current : { ...current, kind: desired };
    });
  }, [sleepAfterDownloads, settings.quitAfterDownloads]);

  // Tick the 15-second post-download countdown.
  useEffect(() => {
    if (!pendingPostAction) return;
    const timer = window.setTimeout(() => {
      if (pendingPostAction.secondsRemaining <= 1) {
        void executePostActionRef.current?.(pendingPostAction.kind);
      } else {
        setPendingPostAction((current) =>
          current
            ? { ...current, secondsRemaining: current.secondsRemaining - 1 }
            : null,
        );
      }
    }, 1000);
    return () => window.clearTimeout(timer);
  }, [pendingPostAction]);

  // Built-in browser download-started events
  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    void api
      .onBrowserDownloadStarted((event) => {
        const translate = createTranslator(languageRef.current);
        const base = translate('browserDownloadStarted');
        setToast(event.fileName ? `${base}: ${event.fileName}` : base);
        void api.listDownloads().then(setJobs).catch(notify);
      })
      .then((fn) => {
        if (disposed) fn();
        else unlisten = fn;
      })
      .catch(() => {});
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, [notify]);

  // Window close confirmation prompt (when closeBehavior === 'ask')
  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    void api
      .onCloseRequested(() => {
        setRememberCloseChoice(false);
        setShowClosePrompt(true);
      })
      .then((fn) => {
        if (disposed) fn();
        else unlisten = fn;
      })
      .catch(() => {});
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, []);

  // Synchronize native system tray menu labels with the active language
  useEffect(() => {
    if (!settingsLoaded) return;
    const translate = createTranslator(settings.language);
    void api.updateTrayLabels(translate('trayOpen'), translate('connectPhoneQr'), translate('trayQuit')).catch(() => {});
  }, [settingsLoaded, settings.language]);

  // CLI startup open-target routing (.torrent file, magnet or downdone:// P2P link)
  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    const pump = () => {
      void openTargetPumpRef.current?.();
    };
    // Subscribe before the first take so a second-instance target queued during
    // frontend startup is not lost. The pump takes at most one target.
    void api
      .onOpenTarget(pump)
      .then((fn) => {
        if (disposed) {
          fn();
          return;
        }
        unlisten = fn;
        listenerReadyRef.current = true;
        pump();
      })
      .catch(() => {
        listenerReadyRef.current = true;
        pump();
      });
    return () => {
      disposed = true;
      listenerReadyRef.current = false;
      unlisten?.();
    };
  }, []);

  // Continue draining only when no modal is open; closing a modal retriggers
  // this effect and the backend queue still owns the remaining targets.
  useEffect(() => {
    if (modal === null && spaceInvite === null) {
      applyingTargetRef.current = false;
      if (listenerReadyRef.current) void openTargetPumpRef.current?.();
    }
  }, [modal, spaceInvite]);

  useEffect(() => {
    if (route.name !== 'share') setSpaceInvite(null);
  }, [route.name]);

  // Startup .torrent default-app prompt (non-intrusive, once per session)
  useEffect(() => {
    if (!settingsLoaded || assocCheckedRef.current) return;
    assocCheckedRef.current = true;
    if (settings.torrentAssociationPromptDismissed) return;
    let disposed = false;
    void api
      .getTorrentAssociationStatus()
      .then((status) => {
        if (!disposed && status.supported && !status.isDefault) {
          setShowTorrentAssocPrompt(true);
        }
      })
      .catch(() => {});
    return () => {
      disposed = true;
    };
  }, [settingsLoaded, settings.torrentAssociationPromptDismissed]);

  // Native Tauri v2 Drag & Drop
  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | undefined;
    const isTorrentFile = (path: string) => path.toLowerCase().endsWith('.torrent');
    try {
      void getCurrentWebview()
        .onDragDropEvent((event) => {
          const payload = event.payload;
          if (payload.type === 'enter') {
            setIsDragOver(
              routeNameRef.current === 'share' ||
                (routeNameRef.current !== 'storage' && payload.paths.some(isTorrentFile)),
            );
          } else if (payload.type === 'leave') {
            setIsDragOver(false);
          } else if (payload.type === 'drop') {
            setIsDragOver(false);
            const dropped = payload.paths ?? [];
            if (dropped.length === 0) return;
            if (routeNameRef.current === 'share' || routeNameRef.current === 'storage') {
              // ShareView and StorageBrowserView route drops themselves.
              return;
            }
            const torrentFile = dropped.find(isTorrentFile);
            if (torrentFile) {
              setModal({ kind: 'torrent', torrentPath: torrentFile });
            }
          }
        })
        .then((fn) => {
          if (disposed) fn();
          else unlisten = fn;
        })
        .catch(() => {});
    } catch {
      // ignore outside Tauri webview (e.g. vite dev in browser)
    }
    return () => {
      disposed = true;
      unlisten?.();
    };
  }, []);

  // Keyboard shortcuts
  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (!(e.ctrlKey || e.metaKey) || e.altKey) return;
      const target = e.target as HTMLElement | null;
      const inEditable =
        target &&
        (target.tagName === 'INPUT' ||
          target.tagName === 'TEXTAREA' ||
          target.tagName === 'SELECT' ||
          target.isContentEditable);
      if (inEditable) return;

      const key = e.key.toLowerCase();
      if (key === 'l') {
        e.preventDefault();
        setModal({ kind: 'link' });
      } else if (key === 'o') {
        e.preventDefault();
        setModal({ kind: 'torrent' });
      } else if (key === '1') {
        e.preventDefault();
        go({ name: 'activeDownloads' });
      } else if (key === '2') {
        e.preventDefault();
        go({ name: 'completedDownloads' });
      } else if (key === '3') {
        e.preventDefault();
        go({ name: 'share' });
      } else if (key === '4') {
        e.preventDefault();
        go({ name: 'addStorage' });
      } else if (e.key === ',') {
        e.preventDefault();
        go({ name: 'settings' });
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [go]);

  // Theme
  useEffect(() => {
    const mq = window.matchMedia('(prefers-color-scheme: dark)');
    const apply = () => {
      document.documentElement.dataset.theme =
        settings.themePreference === 'system'
          ? mq.matches
            ? 'dark'
            : 'light'
          : settings.themePreference;
    };
    apply();
    mq.addEventListener('change', apply);
    return () => mq.removeEventListener('change', apply);
  }, [settings.themePreference]);

  // Toast auto-dismiss
  useEffect(() => {
    if (!toast) return;
    const id = window.setTimeout(() => setToast(''), 5000);
    return () => clearTimeout(id);
  }, [toast]);

  // Cleanup P2P sessions on unmount
  useEffect(() => {
    return () => {
      void p2pSenderRef.current?.cancel();
      void p2pReceiverRef.current?.cancel();
    };
  }, []);

  const update = useCallback(
    async (s: AppSettings) => {
      setSettings(s);
      try {
        setSettings(normalizeSettings(await api.updateSettings(s)));
      } catch (e) {
        notify(e);
        try {
          setSettings(normalizeSettings(await api.getSettings()));
        } catch (e2) {
          notify(e2);
        }
      }
    },
    [notify],
  );

  const handleEnableP2pMethods = useCallback(
    async (mode: 'p2p' | 'torrent') => {
      const next =
        mode === 'p2p'
          ? {
              enableIceTcp: true,
              enableExtraStunServers: true,
              enablePortMapping: true,
              enableIpv6: true,
            }
          : {
              ...settings.p2pConnectivity,
              enablePortMapping: true,
              enableIpv6: true,
            };
      await update({
        ...settings,
        p2pConnectivity: next,
      });
    },
    [settings, update],
  );

  const openP2pSettings = useCallback(() => {
    go({ name: 'settings', focusSection: 'p2p' });
  }, [go]);

  const handleStartP2pSend = useCallback(async (paths: string[], durationHours: number | null = null) => {
    setLastP2pSendPaths(paths);
    setLastP2pSendDurationHours(durationHours);
    if (p2pSenderRef.current) {
      await p2pSenderRef.current.cancel();
    }
    const session = new P2pSenderSession(
      (snap) => setP2pSenderSnap(snap),
      undefined,
      { connectivity: settings.p2pConnectivity },
    );
    p2pSenderRef.current = session;
    await session.start(paths, durationHours);
  }, [settings.p2pConnectivity]);

  const handleExtendP2pSend = useCallback(() => {
    p2pSenderRef.current?.extendResumeWindow();
  }, []);

  const handleRestartP2pSend = useCallback(async () => {
    if (lastP2pSendPaths.length) {
      await handleStartP2pSend(lastP2pSendPaths, lastP2pSendDurationHours);
    }
  }, [lastP2pSendPaths, lastP2pSendDurationHours, handleStartP2pSend]);

  const handleCancelP2pSend = useCallback(async () => {
    await p2pSenderRef.current?.cancel();
  }, []);

  const handleStartP2pReceive = useCallback(
    (
      link: { sessionId: string; secret: string; signalingOrigin: string },
      destinationDir: string,
    ) => {
      void (async () => {
        if (p2pReceiverRef.current) {
          await p2pReceiverRef.current.cancel();
        }
        const session = new P2pReceiverSession(
          (snap) => {
            setP2pReceiverSnap(snap);
            if (snap.status === 'completed' || snap.status === 'failed') {
              void api.listDownloads().then(setJobs).catch(() => {});
            }
          },
          settings.p2pConnectivity,
        );
        p2pReceiverRef.current = session;
        await session.start(link, destinationDir);
      })();
    },
    [settings.p2pConnectivity],
  );

  const handleCancelP2pReceive = useCallback(async () => {
    await p2pReceiverRef.current?.cancel();
  }, []);

  const saved = (a: AccountDto) => {
    setAccounts((prev) => [...prev.filter((x) => x.id !== a.id), a]);
    setModal(null);
    void api.listAccounts().then(setAccounts).catch(notify);
  };

  const connectICloud = async () => {
    setConnectingICloud(true);
    try {
      const account = await api.connectICloudDrive();
      if (account) {
        saved(account);
        go({ name: 'storage', accountId: account.id });
      }
    } catch (error) {
      notify(error);
    } finally {
      setConnectingICloud(false);
    }
  };

  const title =
    route.name === 'home'
      ? 'DownDone'
      : route.name === 'share'
        ? t('share')
        : route.name === 'storages'
          ? t('storages')
          : route.name === 'addStorage'
            ? t('connectStorage')
            : route.name === 'storage'
              ? accounts.find((a) => a.id === route.accountId)?.displayName ?? t('storages')
              : route.name === 'activeDownloads'
                ? t('active')
                : route.name === 'completedDownloads'
                  ? t('completed')
                  : t('settings');

  const prevRoute = history.length > 1 ? history[history.length - 2] : null;
  const backLabel = prevRoute
    ? prevRoute.name === 'home'
      ? t('home')
      : prevRoute.name === 'storages'
        ? t('clouds')
        : prevRoute.name === 'storage'
          ? accounts.find((a) => a.id === prevRoute.accountId)?.displayName ?? t('storages')
          : prevRoute.name === 'share'
            ? t('share')
            : prevRoute.name === 'activeDownloads'
              ? t('active')
              : prevRoute.name === 'completedDownloads'
                ? t('completed')
                : prevRoute.name === 'addStorage'
                  ? t('connectStorage')
                  : prevRoute.name === 'settings'
                    ? t('settings')
                    : t('back')
    : t('back');

  const navigate = (path: string) => {
    if (path === '/share') go({ name: 'share' });
    else if (path === '/storages') go({ name: 'storages' });
    else if (path === '/add-storage') go({ name: 'addStorage' });
    else if (path === '/active') go({ name: 'activeDownloads' });
    else if (path === '/completed') go({ name: 'completedDownloads' });
    else if (path.startsWith('/storage/')) {
      go({ name: 'storage', accountId: decodeURIComponent(path.slice(9)) });
    }
  };

  const startSharePhonePairing = () => {
    const pairing = lanWorkspaceUpdate.current.then(() =>
      routeNameRef.current === 'share' ? api.lanMobileStart() : null,
    );
    lanWorkspaceUpdate.current = pairing.then(() => {}, () => {});
    return pairing;
  };

  const incoming = lan?.incoming.find((request) => request.offer.os === 'mobile') ?? lan?.incoming[0];

  return (
    <div className="app">
      <HeaderBar
        updateAvailable={!!updater.state.availableVersion || componentUpdates.length > 0}
        title={title}
        showLogo={route.name === 'home'}
        canGoBack={history.length > 1}
        backLabel={backLabel}
        preventSleep={settings.preventSleep}
        sleepAfterDownloads={sleepAfterDownloads}
        quitAfterDownloads={settings.quitAfterDownloads}
        mini={mini}
        language={settings.language}
        onBack={back}
        onSettings={() => go({ name: 'settings' })}
        onToggleMini={() => void toggleMini()}
        onTogglePreventSleep={() =>
          void update({ ...settings, preventSleep: !settings.preventSleep })
        }
        onToggleSleepAfterDownloads={() =>
          setSleepAfterDownloads((enabled) => !enabled)
        }
        onToggleQuitAfterDownloads={() =>
          void update({ ...settings, quitAfterDownloads: !settings.quitAfterDownloads })
        }
      />

      {pendingPostAction && (
        <div
          className={`post-download-banner ${pendingPostAction.kind === 'quit' ? 'quit' : 'sleep'}`}
          role="status"
          aria-live="polite"
        >
          <span className="post-download-banner-icon" aria-hidden="true">
            {pendingPostAction.kind === 'quit' ? <Power size={15} /> : <Moon size={15} />}
          </span>
          <span className="post-download-banner-text">
            {pendingPostAction.kind === 'sleep'
              ? t('postDownloadSleepCountdown', { seconds: pendingPostAction.secondsRemaining })
              : pendingPostAction.kind === 'quit'
                ? t('postDownloadQuitCountdown', { seconds: pendingPostAction.secondsRemaining })
                : t('postDownloadSleepQuitCountdown', { seconds: pendingPostAction.secondsRemaining })}
          </span>
          <div className="post-download-banner-actions">
            <button
              type="button"
              className="primary"
              onClick={() => void executePostAction(pendingPostAction.kind)}
            >
              {pendingPostAction.kind === 'sleep'
                ? t('sleepNow')
                : pendingPostAction.kind === 'quit'
                  ? t('quitNow')
                  : t('sleepAndQuitNow')}
            </button>
            <button
              type="button"
              onClick={() => {
                setPendingPostAction(null);
                setSleepAfterDownloads(false);
              }}
            >
              {t('cancel')}
            </button>
          </div>
        </div>
      )}

      {route.name === 'share' && incoming && (
        <LanIncomingBanner key={incoming.id} request={incoming} language={settings.language}
          inline defaultDirectory={settings.defaultDownloadDir} onError={notify} />
      )}
      {!incoming && lan?.lastReceived && (
        <LanReceivedBanner received={lan.lastReceived} language={settings.language} onError={notify} />
      )}

      {route.name === 'home' && (
        <BentoHomeView
          lan={lan}
          p2pSender={p2pSenderSnap}
          p2pReceiver={p2pReceiverSnap}
          accounts={accounts}
          jobs={jobs}
          language={settings.language}
          mini={mini}
          isDragOver={isDragOver}
          onNavigate={navigate}
          onOpenLink={() => setModal({ kind: 'link' })}
          onOpenTorrent={() => setModal({ kind: 'torrent' })}
          onRevealFile={(path) => run(() => api.revealInExplorer(path))}
          onPause={(id) => run(() => api.pauseDownload(id))}
          onResume={(id) => run(() => api.resumeDownload(id))}
          onCancel={(id) => run(() => api.cancelDownload(id))}
          onStopSeeding={(id) => run(() => api.stopSeeding(id))}
          onPauseAll={() => run(api.pauseAllDownloads)}
          onResumeAll={() => run(api.resumeAllDownloads)}
          onRemove={(id) => run(() => api.removeDownload(id))}
        />
      )}

      {route.name === 'storages' && (
        <StoragesView
          accounts={accounts}
          language={settings.language}
          onOpen={(accountId) => go({ name: 'storage', accountId })}
          onAdd={() => go({ name: 'addStorage' })}
        />
      )}

      {route.name === 'addStorage' && (
        <AddStorageView
          components={components}
          language={settings.language}
          connectingICloud={connectingICloud}
          onConnectICloud={() => void connectICloud()}
          onConnect={(p) =>
            setModal(p === 'yandex' ? { kind: 'yandex' } : { kind: 'cloud', provider: p })
          }
        />
      )}

      {route.name === 'storage' && (
        <StorageBrowserView
          key={JSON.stringify([route.accountId, route.initialPath])}
          accountId={route.accountId}
          initialPath={route.initialPath}
          accounts={accounts}
          settings={settings}
          jobs={jobs}
          onAccount={(accountId) =>
            setHistory((h) => [...h.slice(0, -1), { name: 'storage', accountId }])
          }
          onSettings={() => go({ name: 'settings' })}
          onConflict={(paths, description) =>
            new Promise((resolve) => setConflict({ paths, description, resolve }))
          }
          onToast={setToast}
        />
      )}

      {(route.name === 'activeDownloads' || route.name === 'completedDownloads') && (
        <DownloadsView
          jobs={jobs}
          mode={route.name === 'activeDownloads' ? 'active' : 'completed'}
          language={settings.language}
          p2pConnectivity={settings.p2pConnectivity}
          onEnableP2pMethods={handleEnableP2pMethods}
          onOpenP2pSettings={openP2pSettings}
          run={run}
          confirmHistory={() => setModal({ kind: 'history' })}
          onSettings={() => go({ name: 'settings' })}
          openSourceFolder={(accountId, initialPath) => go({ name: 'storage', accountId, initialPath })}
        />
      )}

      {(route.name === 'share' || keepSpaceOpen) && (
        <div style={{ display: route.name === 'share' ? 'contents' : 'none' }}>
        <ShareView
          keepSpaceOpen={keepSpaceOpen}
          pendingInvite={spaceInvite}
          dismissInvite={() => setSpaceInvite(null)}
          lan={lan}
          jobs={jobs}
          language={settings.language}
          stagedPaths={stagedSharePaths}
          isDragOver={isDragOver}
          phoneRequestPending={incoming?.offer.os === 'mobile'}
          onStartPhonePairing={startSharePhonePairing}
          onChangeStagedPaths={setStagedSharePaths}
          p2pSender={p2pSenderSnap}
          p2pReceiver={p2pReceiverSnap}
          p2pConnectivity={settings.p2pConnectivity}
          onEnableP2pMethods={handleEnableP2pMethods}
          onOpenP2pSettings={openP2pSettings}
          onStartP2pSend={handleStartP2pSend}
          canRestartP2pSend={lastP2pSendPaths.length > 0}
          onExtendP2pSend={handleExtendP2pSend}
          onRestartP2pSend={handleRestartP2pSend}
          onCancelP2pSend={handleCancelP2pSend}
          onCancelP2pReceive={handleCancelP2pReceive}
          onError={notify}
        />
        </div>
      )}

      {route.name === 'settings' && (
        <SettingsView
          updater={updater}
          lan={lan}
          onLanError={notify}
          settings={settings}
          focusSection={route.focusSection}
          accounts={accounts}
          components={components}
          componentProgress={componentProgress}
          componentDownloading={componentDownloading}
          componentUpdates={componentUpdates}
          checkingComponentUpdates={checkingComponentUpdates}
          componentUpdatesStatus={componentUpdatesStatus}
          onCheckComponentUpdates={checkComponentUpdates}
          onUpdateComponent={updateSingleComponent}
          onUpdateAllComponents={updateAllComponents}
          downloadComponents={downloadComponents}
          update={update}
          onSyncSettings={(s) => setSettings(normalizeSettings(s))}
          run={run}
          onToast={setToast}
          onAdd={() => go({ name: 'addStorage' })}
          onRename={(account) => setModal({ kind: 'rename', account })}
          onDelete={(account) => setModal({ kind: 'delete', account })}
          onReconnect={(account, provider) => setModal({ kind: 'cloud', provider, account })}
        />
      )}

      {route.name !== 'home' && (
        <DownloadBottomBar
          jobs={jobs}
          language={settings.language}
          onOpen={() => go({ name: 'activeDownloads' })}
        />
      )}

      {route.name !== 'share' && incoming && (
        <LanIncomingBanner
          key={incoming.id}
          request={incoming}
          language={settings.language}
          onError={notify}
        />
      )}

      {toast && (
        <div className="global-toast" role="status">
          <span>{toast}</span>
          <button className="toast-close" onClick={() => setToast('')} aria-label={t('close')}>
            ×
          </button>
        </div>
      )}

      {modal?.kind === 'link' && (
        <LinkDownloadModal
          settings={settings}
          components={components}
          componentProgress={componentProgress}
          componentDownloading={componentDownloading}
          downloadComponents={downloadComponents}
          initialUrl={modal.initialUrl}
          onClose={() => setModal(null)}
          onEnqueued={() => void refresh()}
          onOpenMagnet={(magnetUri) => setModal({ kind: 'torrent', magnetUri })}
          onOpenTorrentFile={(torrentPath) => setModal({ kind: 'torrent', torrentPath })}
          onStartP2pReceive={handleStartP2pReceive}
        />
      )}

      {modal?.kind === 'torrent' && (
        <TorrentModal
          settings={settings}
          components={components}
          componentProgress={componentProgress}
          componentDownloading={componentDownloading}
          downloadComponents={downloadComponents}
          onUpdateSettings={update}
          initialTorrentPath={modal.torrentPath}
          initialMagnetUri={modal.magnetUri}
          onClose={() => setModal(null)}
          onEnqueued={() => void refresh()}
        />
      )}

      {modal?.kind === 'yandex' && (
        <AddYandexModal
          language={settings.language}
          onClose={() => setModal(null)}
          onSaved={saved}
        />
      )}

      {modal?.kind === 'cloud' && (
        <AddCloudOAuthModal
          provider={modal.provider}
          reconnectAccount={modal.account}
          language={settings.language}
          onClose={() => setModal(null)}
          onSaved={saved}
        />
      )}

      {modal?.kind === 'rename' && (
        <RenameAccountModal
          account={modal.account}
          language={settings.language}
          onClose={() => setModal(null)}
          onSaved={saved}
        />
      )}

      {modal?.kind === 'delete' && (
        <ConfirmModal
          title={`${modal.account.source === 'localFolder' ? t('disconnectPhone') : ru ? 'Удалить' : 'Delete'} ${modal.account.displayName}?`}
          confirmLabel={modal.account.source === 'localFolder' ? t('disconnectPhone') : ru ? 'Удалить' : 'Delete'}
          destructive
          language={settings.language}
          onCancel={() => setModal(null)}
          onConfirm={() => {
            const id = modal.account.id;
            setModal(null);
            run(() => api.deleteAccount(id));
          }}
        />
      )}

      {modal?.kind === 'history' && (
        <ConfirmModal
          title={ru ? 'Очистить историю?' : 'Clear history?'}
          confirmLabel={ru ? 'Очистить' : 'Clear'}
          destructive
          language={settings.language}
          onCancel={() => setModal(null)}
          onConfirm={() => {
            setModal(null);
            run(api.clearDownloadHistory);
          }}
        />
      )}

      {showTorrentAssocPrompt && !modal && (
        <div
          className="modal-backdrop"
          onMouseDown={(e) => {
            if (e.target === e.currentTarget) setShowTorrentAssocPrompt(false);
          }}
        >
          <div className="modal" role="dialog" aria-modal="true" aria-label={t('torrentAssocTitle')}>
            <h2>{t('torrentAssocTitle')}</h2>
            <p className="modal-copy">{t('torrentAssocBody')}</p>
            <div className="modal-actions">
              <button
                type="button"
                disabled={registeringTorrentAssoc}
                onClick={() => {
                  setShowTorrentAssocPrompt(false);
                  void update({ ...settings, torrentAssociationPromptDismissed: true });
                }}
              >
                {t('torrentAssocDontAsk')}
              </button>
              <button
                type="button"
                disabled={registeringTorrentAssoc}
                onClick={() => setShowTorrentAssocPrompt(false)}
              >
                {t('torrentAssocNotNow')}
              </button>
              <button
                type="button"
                className="primary"
                disabled={registeringTorrentAssoc}
                onClick={() => {
                  setRegisteringTorrentAssoc(true);
                  void api
                    .registerTorrentAssociation()
                    .then((res) => {
                      setToast(
                        res.isDefault
                          ? t('torrentAssocIsDefault')
                          : t('torrentAssocRegisteredHint'),
                      );
                      setShowTorrentAssocPrompt(false);
                    })
                    .catch(notify)
                    .finally(() => setRegisteringTorrentAssoc(false));
                }}
              >
                {t('torrentAssocSetDefault')}
              </button>
            </div>
          </div>
        </div>
      )}

      {conflict && (
        <ConflictModal
          paths={conflict.paths}
          description={conflict.description}
          language={settings.language}
          onChoose={(choice) => {
            conflict.resolve(choice);
            setConflict(null);
          }}
        />
      )}

      {showClosePrompt && (
        <div
          className="modal-backdrop"
          onMouseDown={(e) => {
            if (e.target === e.currentTarget) setShowClosePrompt(false);
          }}
        >
          <div className="modal" role="dialog" aria-modal="true" aria-label={t('closePromptTitle')}>
            <h2>{t('closePromptTitle')}</h2>
            <p className="modal-copy">{t('closePromptBody')}</p>
            <label className="inline-check" style={{ marginTop: 12 }}>
              <input
                type="checkbox"
                checked={rememberCloseChoice}
                onChange={(e) => setRememberCloseChoice(e.target.checked)}
              />
              <span>{t('closePromptRemember')}</span>
            </label>
            <div className="modal-actions">
              <button type="button" onClick={() => setShowClosePrompt(false)}>
                {t('cancel')}
              </button>
              <button
                type="button"
                className="danger"
                onClick={() => {
                  const shouldRemember = rememberCloseChoice;
                  setShowClosePrompt(false);
                  void (async () => {
                    if (shouldRemember) {
                      await update({ ...settings, closeBehavior: 'quit' });
                    }
                    await api.quitApp().catch(notify);
                  })();
                }}
              >
                {t('closePromptQuit')}
              </button>
              <button
                type="button"
                className="primary"
                onClick={() => {
                  const shouldRemember = rememberCloseChoice;
                  setShowClosePrompt(false);
                  void (async () => {
                    if (shouldRemember) {
                      await update({ ...settings, closeBehavior: 'minimizeToTray' });
                    }
                    await api.hideToTray().catch(notify);
                  })();
                }}
              >
                {t('closePromptMinimize')}
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
