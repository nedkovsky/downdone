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
export function startNativeSpaceHost(spaceId: string, notify: (event: SpaceHostEvent) => void) {
  if (!import.meta.env.DEV) throw new Error('Shared spaces unavailable');
  return startSpaceHost(spaceId, nativePolicy, notify);
}
