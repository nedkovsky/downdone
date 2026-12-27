import { listen } from '@tauri-apps/api/event';
import { hostCatalogChannels } from './spaceHostChannel.ts';
import { invoke } from '@tauri-apps/api/core';
import { startSpaceHost } from './spaceHost.ts';
import type { HostPolicy, SpaceHostEvent } from './spaceHost.ts';

const nativePolicy: HostPolicy = {
  describe: spaceId => invoke('spaces_host_describe', { spaceId }),
  proof: (spaceId, nonce, token) => invoke('spaces_host_proof', { spaceId, nonce, token }),
  admit: (spaceId, join, manualDecision) => invoke('spaces_host_admit', { spaceId, join, manualDecision }),
  disconnect: (spaceId, peerId) => invoke('spaces_host_disconnect', { spaceId, peerId }),
};

// Debug-only until data channels and the canvas are connected on both platforms.
export async function startNativeSpaceHost(spaceId: string, notify: (event: SpaceHostEvent) => void) {
  if (!import.meta.env.DEV) throw new Error('Shared spaces unavailable');
  let host: Awaited<ReturnType<typeof startSpaceHost>> | undefined;
  const channels = hostCatalogChannels(spaceId, {
    offer: (peer, sdp) => host?.offer(peer, sdp),
    sendIce: (peer, candidate) => host?.sendIce(peer, candidate),
  }, request => invoke<string>('spaces_host_catalog', request), undefined,
  request => invoke<string>('spaces_host_move', request));
  const unlisten = await listen<[string, string]>('space-member-revoked', ({ payload: [id, peer] }) => {
    if (id !== spaceId) return;
    channels.remove(peer);
    host?.revoke(peer);
  });
  try {
    host = await startSpaceHost(spaceId, nativePolicy, event => {
      if (event.type === 'ended') unlisten();
      channels.handle(event);
      notify(event);
    });
    return host;
  } catch (error) {
    channels.close();
    unlisten();
    throw error;
  }
}
