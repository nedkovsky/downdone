import { onSpaceDownload } from './spaceDownloads.ts';
import type { CursorPolicy } from './spaceCursorHost.ts';
import { listen } from '@tauri-apps/api/event';
import {
  hostCatalogChannels,
  isRevision,
  type HostActiveDrag,
  type HostDragDisplayPosition,
  type HostDragEvent,
  type OrganizerDragFinishResult,
  type SpaceFileStatusHostMetrics,
} from './spaceHostChannel.ts';
import type {
  SpaceFileStatusEvent,
  SpaceLiveFileStatus,
} from '../../../../../Server/signaling/public/assets/space-file-status.js';
import { invoke } from '@tauri-apps/api/core';
import { startSpaceHost } from './spaceHost.ts';
import type { HostDescriptor, HostPolicy, SpaceHostEvent } from './spaceHost.ts';

export const SPACE_MEMBER_REVOKED_EVENT = 'space-member-revoked';
export const SPACE_CATALOG_CHANGED_EVENT = 'space-catalog-changed';

export interface SpaceCatalogChangedPayload {
  spaceId: string;
  revision: string;
}

export interface NativeSpaceHostOptions {
  onCursor?: CursorPolicy['onCursor'];
  onCatalogChanged?: (revision: string) => void;
  onDrag?: (event: HostDragEvent) => void;
  onFileStatus?: (event: SpaceFileStatusEvent) => void;
}

const lastDragTokenBySpace = new Map<string, number>();

function currentDragTokenFloor(spaceId: string): number {
  return lastDragTokenBySpace.get(spaceId) ?? 0;
}

function recordDragTokenFloor(spaceId: string, token: number): void {
  if (Number.isSafeInteger(token) && token > (lastDragTokenBySpace.get(spaceId) ?? 0)) {
    lastDragTokenBySpace.set(spaceId, token);
  }
}

type Unlisten = () => void | Promise<void>;
type HostHandle = Awaited<ReturnType<typeof startSpaceHost>>;
type HostChannels = ReturnType<typeof hostCatalogChannels>;

export interface NativeSpaceHostDeps {
  isDev: boolean;
  invoke: <T>(command: string, args?: Record<string, unknown>) => Promise<T>;
  listen: <T>(event: string, handler: (event: { payload: T }) => void) => Promise<Unlisten>;
  startHost?: (
    spaceId: string,
    policy: HostPolicy,
    notify: (event: SpaceHostEvent) => void,
  ) => Promise<HostHandle>;
  createPeer?: (config: RTCConfiguration) => RTCPeerConnection;
}

function parseCatalogChangedPayload(payload: unknown): SpaceCatalogChangedPayload | null {
  if (typeof payload !== 'object' || payload === null || Array.isArray(payload)) return null;
  const record = payload as Record<string, unknown>;
  if (typeof record.spaceId !== 'string' || !record.spaceId) return null;
  if (!isRevision(record.revision)) return null;
  return { spaceId: record.spaceId, revision: record.revision };
}

function createNativePolicy(invokeFn: NativeSpaceHostDeps['invoke']): HostPolicy {
  return {
    describe: spaceId => invokeFn('spaces_host_describe', { spaceId }),
    register: spaceId => invokeFn('spaces_host_register', { spaceId }),
    proof: (spaceId, nonce) => invokeFn('spaces_host_proof', { spaceId, nonce }),
    admit: (spaceId, join, manualDecision) => invokeFn('spaces_host_admit', { spaceId, join, manualDecision }),
    disconnect: (spaceId, peerId) => invokeFn('spaces_host_disconnect', { spaceId, peerId }),
  };
}

export async function startNativeSpaceHostWithDeps(
  spaceId: string,
  notify: (event: SpaceHostEvent) => void,
  options: NativeSpaceHostOptions | undefined,
  deps: NativeSpaceHostDeps,
): Promise<
  HostHandle & {
    publishCursor(x: number, y: number): boolean;
    hideCursor(): boolean;
    beginOrganizerDrag: HostChannels['beginOrganizerDrag'];
    previewOrganizerDrag: HostChannels['previewOrganizerDrag'];
    cancelOrganizerDrag: HostChannels['cancelOrganizerDrag'];
    finishOrganizerDrag: (request: Parameters<HostChannels['finishOrganizerDrag']>[0]) => Promise<OrganizerDragFinishResult>;
    activeDrags: () => HostActiveDrag[];
    displayPosition: (
      item: Parameters<HostChannels['displayPosition']>[0],
      parentZone?: Parameters<HostChannels['displayPosition']>[1],
    ) => HostDragDisplayPosition | null;
    displayZonePosition: (
      zone: Parameters<HostChannels['displayZonePosition']>[0],
    ) => HostDragDisplayPosition | null;
    fileStatus: (itemId: string) => SpaceLiveFileStatus | null;
    allFileStatuses: () => Record<string, SpaceLiveFileStatus>;
    downloads: HostChannels;
    requestTransfer: HostChannels['requestTransfer'];
    cancelTransfer: HostChannels['cancelTransfer'];
    activeTransferGrants: HostChannels['activeTransferGrants'];
    readyTransferIds: HostChannels['readyTransferIds'];
    fileStatusMetrics: () => SpaceFileStatusHostMetrics;
    reverifyOrganizerFiles: (itemIds?: string[]) => Promise<void>;
    invalidateOrganizerBinding: (itemId: string) => Promise<void>;
  }
> {
  if (!deps.isDev) throw new Error('Shared spaces unavailable');
  let host: HostHandle | undefined;
  let ended = false;
  const sessionId = typeof crypto?.randomUUID === 'function'
    ? crypto.randomUUID()
    : `host-${Date.now()}-${Math.random().toString(16).slice(2)}`;
  let sessionRegistered = false;
  const setSessionInactive = () => {
    if (!sessionRegistered) return;
    sessionRegistered = false;
    try {
      void Promise.resolve(
        deps.invoke('spaces_host_session_active', { spaceId, sessionId, active: false }),
      ).catch(() => {});
    } catch {}
  };
  const unlisteners: Unlisten[] = [];
  const stopListening = () => {
    const active = unlisteners.splice(0);
    for (const unlisten of active) {
      try {
        void Promise.resolve(unlisten()).catch(() => {});
      } catch {}
    }
  };
  let organizer: Pick<HostDescriptor, 'organizerDeviceId' | 'organizerPublicKeyB64' | 'expiresAtMs'> | undefined;
  const policy = createNativePolicy(deps.invoke);
  const describe = policy.describe;
  policy.describe = async id => {
    const result = await describe(id);
    if (!ended && result.spaceId === spaceId) {
      const { organizerDeviceId, organizerPublicKeyB64, expiresAtMs } = result;
      organizer = { organizerDeviceId, organizerPublicKeyB64, expiresAtMs };
    }
    return result;
  };
  const channels = hostCatalogChannels(
    spaceId,
    {
      offer: (peer, sdp) => host?.offer(peer, sdp),
      sendIce: (peer, candidate) => host?.sendIce(peer, candidate),
    },
    request => deps.invoke<string>('spaces_host_catalog', request),
    deps.createPeer,
    request => deps.invoke<string>('spaces_host_move', request),
    revision => { if (!ended) options?.onCatalogChanged?.(revision); },
    request => deps.invoke<string>('spaces_host_zone', request),
    request => deps.invoke<string>('spaces_host_change', request),
    { participants: request => deps.invoke('spaces_host_cursor_participants', request), onCursor: options?.onCursor },
    {
      target: request => deps.invoke('spaces_host_drag_target', request),
      operationTargets: request => deps.invoke('spaces_host_drag_operation_targets', request),
      organizerTarget: request => deps.invoke('spaces_host_organizer_drag_target', request),
      organizerCommit: request => deps.invoke<string>('spaces_host_organizer_drag_commit', request),
      onDrag: options?.onDrag,
      initialDragToken: currentDragTokenFloor(spaceId),
      onDragToken: token => recordDragTokenFloor(spaceId, token),
    },
    {
      hostSessionId: sessionId,
      openSession: req => deps.invoke('spaces_host_file_status_open', req),
      closeSession: req => deps.invoke('spaces_host_file_status_close', req),
      syncCatalog: req => deps.invoke('spaces_host_file_status_sync_catalog', req),
      subscribe: req => deps.invoke('spaces_host_file_status_subscribe', req),
      disconnectPeer: req => deps.invoke('spaces_host_file_status_disconnect_peer', req),
      report: req => deps.invoke('spaces_host_file_status_report', req),
      invalidate: req => deps.invoke('spaces_host_file_status_invalidate', req),
      invalidateOrganizer: req => deps.invoke('spaces_host_file_status_invalidate_organizer', req),
      beginOrganizerReverify: req => deps.invoke('spaces_host_file_status_reverify_organizer_begin', req),
      runOrganizerReverify: req => deps.invoke('spaces_host_file_status_reverify_organizer_run', req),
      onFileStatus: options?.onFileStatus,
    },
    {
      organizer: () => organizer,
      owner: req => deps.invoke('spaces_host_direct_owner', req),
      issue: req => deps.invoke('spaces_host_issue_direct_grant', req),
      sign: req => deps.invoke('spaces_direct_sign', req),
      onDownload: onSpaceDownload,
      readChunk: req => deps.invoke('spaces_direct_read_chunk', req),
      redeem: req => deps.invoke('spaces_direct_redeem', req),
    },
  );
  const startHost = deps.startHost ?? startSpaceHost;
  try {
    const unlistenRevoked = await deps.listen<unknown>(SPACE_MEMBER_REVOKED_EVENT, ({ payload }) => {
      if (ended || !Array.isArray(payload)) return;
      const [id, peer] = payload;
      if (id !== spaceId || typeof peer !== 'string' || !peer) return;
      channels.remove(peer);
      host?.revoke(peer);
    });
    unlisteners.push(unlistenRevoked);

    const unlistenCatalog = await deps.listen<unknown>(SPACE_CATALOG_CHANGED_EVENT, ({ payload }) => {
      if (ended) return;
      const parsed = parseCatalogChangedPayload(payload);
      if (!parsed || parsed.spaceId !== spaceId) return;
      channels.notifyCatalogChanged(parsed.revision);
    });
    unlisteners.push(unlistenCatalog);

    await deps.invoke('spaces_host_session_active', { spaceId, sessionId, active: true });
    sessionRegistered = true;

    host = await startHost(spaceId, policy, event => {
      if (event.type === 'ended') {
        ended = true;
        setSessionInactive();
        stopListening();
      }
      channels.handle(event);
      notify(event);
    });
    if (ended) {
      setSessionInactive();
      stopListening();
      channels.close();
    }
    const activeHost = host;
    return {
      close() {
        try {
          activeHost.close();
        } finally {
          ended = true;
          setSessionInactive();
          stopListening();
          channels.close();
        }
      },
      publishCursor: channels.publishCursor,
      hideCursor: channels.hideCursor,
      beginOrganizerDrag: channels.beginOrganizerDrag,
      previewOrganizerDrag: channels.previewOrganizerDrag,
      cancelOrganizerDrag: channels.cancelOrganizerDrag,
      finishOrganizerDrag: channels.finishOrganizerDrag,
      activeDrags: channels.activeDrags,
      displayPosition: channels.displayPosition,
      displayZonePosition: channels.displayZonePosition,
      fileStatus: channels.fileStatus,
      allFileStatuses: channels.allFileStatuses,
      fileStatusMetrics: channels.fileStatusMetrics,
      downloads: channels,
      requestTransfer: channels.requestTransfer,
      cancelTransfer: channels.cancelTransfer,
      activeTransferGrants: channels.activeTransferGrants,
      readyTransferIds: channels.readyTransferIds,
      reverifyOrganizerFiles: channels.reverifyOrganizerFiles,
      invalidateOrganizerBinding: channels.invalidateOrganizerBinding,
      revoke: peerId => activeHost.revoke(peerId),
      decide: (requestId, approve) => activeHost.decide(requestId, approve),
      offer: (peerId, sdp) => activeHost.offer(peerId, sdp),
      sendIce: (peerId, candidate) => activeHost.sendIce(peerId, candidate),
    };
  } catch (error) {
    ended = true;
    setSessionInactive();
    channels.close();
    stopListening();
    throw error;
  }
}

// Debug-only until data channels and the canvas are connected on both platforms.
export async function startNativeSpaceHost(
  spaceId: string,
  notify: (event: SpaceHostEvent) => void,
  options?: NativeSpaceHostOptions,
) {
  if (!import.meta.env.DEV) throw new Error('Shared spaces unavailable');
  return startNativeSpaceHostWithDeps(spaceId, notify, options, {
    isDev: true,
    invoke,
    listen,
  });
}
