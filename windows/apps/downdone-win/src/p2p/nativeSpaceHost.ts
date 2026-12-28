import type { CursorPolicy } from './spaceCursorHost.ts';
import { listen } from '@tauri-apps/api/event';
import { hostCatalogChannels, isRevision } from './spaceHostChannel.ts';
import { invoke } from '@tauri-apps/api/core';
import { startSpaceHost } from './spaceHost.ts';
import type { HostPolicy, SpaceHostEvent } from './spaceHost.ts';

export const SPACE_MEMBER_REVOKED_EVENT = 'space-member-revoked';
export const SPACE_CATALOG_CHANGED_EVENT = 'space-catalog-changed';

export interface SpaceCatalogChangedPayload {
  spaceId: string;
  revision: string;
}

export interface NativeSpaceHostOptions {
  onCursor?: CursorPolicy['onCursor'];
  onCatalogChanged?: (revision: string) => void;
}

type Unlisten = () => void | Promise<void>;
type HostHandle = Awaited<ReturnType<typeof startSpaceHost>>;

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
): Promise<HostHandle & { publishCursor(x: number, y: number): boolean; hideCursor(): boolean }> {
  if (!deps.isDev) throw new Error('Shared spaces unavailable');
  let host: HostHandle | undefined;
  let ended = false;
  const unlisteners: Unlisten[] = [];
  const stopListening = () => {
    const active = unlisteners.splice(0);
    for (const unlisten of active) {
      try {
        void Promise.resolve(unlisten()).catch(() => {});
      } catch {}
    }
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

    host = await startHost(spaceId, createNativePolicy(deps.invoke), event => {
      if (event.type === 'ended') {
        ended = true;
        stopListening();
      }
      channels.handle(event);
      notify(event);
    });
    if (ended) {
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
          stopListening();
          channels.close();
        }
      },
      publishCursor: channels.publishCursor,
      hideCursor: channels.hideCursor,
      revoke: peerId => activeHost.revoke(peerId),
      decide: (requestId, approve) => activeHost.decide(requestId, approve),
      offer: (peerId, sdp) => activeHost.offer(peerId, sdp),
      sendIce: (peerId, candidate) => activeHost.sendIce(peerId, candidate),
    };
  } catch (error) {
    ended = true;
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
