import {
  createCursorGuest, createCursorHost, type CursorEvent, type CursorHandle,
} from '../../../../../Server/signaling/public/assets/space-cursor.js';

type Participants = {
  ownerId: string; ownerName: string; name: string; role: 'member' | 'viewer';
  generation: string; expiresAtMs: number | null;
};
export type CursorPolicy = {
  participants(request: {spaceId: string; peerId: string; peerKey: string}): Promise<Participants>;
  onCursor?: (event: CursorEvent) => void;
};
export type CursorLink = {
  close(): void;
  refresh(generation: string): void;
  sendUnordered(bytes: Uint8Array<ArrayBuffer>): boolean;
  isAuthorized(): boolean;
};
export type CursorLinkHooks = {
  onMessage?: (
    data: ArrayBuffer,
    info: { role: 'member' | 'viewer'; generation: string; expiresAtMs: number | null },
  ) => boolean;
  onDetach?: () => void;
  onGeneration?: (generation: bigint) => void;
};

// Resolve identity from native membership once per DCEP connection and access generation. The catalog
// session owns revocation, expiration and channel replacement.
export function createSpaceCursorHost(spaceId: string, policy?: CursorPolicy) {
  const relay = createCursorHost();
  let owner: CursorHandle | undefined;
  let observer: CursorHandle | undefined;
  let activeGeneration: bigint | undefined;
  let closed = false;
  const links = new Set<CursorLink>();

  function reset() {
    owner?.close();
    owner = undefined;
    observer?.close();
    observer = undefined;

  }

  function accept(dc: RTCDataChannel, peerId: string, peerKey: string, generation: string,
                  current: () => boolean, maxBytes: number, hooks?: CursorLinkHooks): CursorLink | undefined {
    if (!policy || closed || dc.label !== 'downdone-space-cursor-v1' || dc.ordered ||
        dc.maxRetransmits !== 0 || dc.maxPacketLifeTime !== null || !current()) {
      dc.close();
      return;
    }
    dc.binaryType = 'arraybuffer';
    let handle: CursorHandle | undefined;
    let attempt = 0;
    let requested: string | undefined;
    const link: CursorLink = {
      refresh(next) {
        if (!links.has(link) || requested === next) return;
        requested = next;
        const token = ++attempt;
        dc.onmessage = null;
        handle?.close();
        handle = undefined;
        void authorize(next, token).catch(() => { if (token === attempt) link.close(); });
      },
      sendUnordered(bytes) {
        if (!links.has(link) || !handle || !current() || dc.readyState !== 'open' ||
            bytes.byteLength === 0 || bytes.byteLength > Math.min(1024, maxBytes) ||
            dc.bufferedAmount + bytes.byteLength > 4096) {
          return false;
        }
        try {
          dc.send(bytes);
          return true;
        } catch {
          return false;
        }
      },
      isAuthorized: () => links.has(link) && handle !== undefined && dc.readyState === 'open',
      close() {
        if (!links.delete(link)) return;
        dc.onclose = dc.onerror = dc.onmessage = null;
        const prev = handle;
        handle = undefined;
        prev?.close();
        try { dc.close(); } catch {}
        try { hooks?.onDetach?.(); } catch {}
      },
    };
    links.add(link);
    dc.onclose = dc.onerror = link.close;
    const authorize = async (generation: string, token: number) => {
      const info = await policy.participants({ spaceId, peerId, peerKey });
      if (token !== attempt) return;
      if (closed || !links.has(link) || !current() || info.generation !== generation ||
          (info.role !== 'member' && info.role !== 'viewer') || info.ownerId === peerId ||
          (info.expiresAtMs !== null && !Number.isSafeInteger(info.expiresAtMs))) return link.close();
      const gen = BigInt(generation);
      if (activeGeneration !== undefined && activeGeneration > gen) return link.close();
      if (activeGeneration !== gen) {
        reset();
        activeGeneration = gen;
        try { hooks?.onGeneration?.(gen); } catch {}
      }
      const live = () => !closed && activeGeneration === gen &&
        (info.expiresAtMs === null || Date.now() < info.expiresAtMs);
      if (!live()) return link.close();
      if (!owner) {
        observer = createCursorGuest({
          selfId: info.ownerId, role: 'organizer', current: live, send() {},
          onCursor: event => policy.onCursor?.(event),
        });
        owner = relay.attach({
          peerId: info.ownerId, name: info.ownerName, role: 'organizer', current: live,
          send: bytes => { observer?.receive(bytes); },
        });
      }
      handle = relay.attach({
        peerId, name: info.name, role: info.role,
        current: () => live() && current() && dc.readyState === 'open',
        send(bytes) {
          if (bytes.length <= maxBytes && dc.bufferedAmount + bytes.length <= 4096) dc.send(bytes);
        },
      });
      const authInfo = { role: info.role, generation: info.generation, expiresAtMs: info.expiresAtMs };
      dc.onmessage = ({ data }) => {
        if (token !== attempt || !links.has(link) || !(data instanceof ArrayBuffer)) return;
        if (hooks?.onMessage) {
          try { if (hooks.onMessage(data, authInfo)) return; }
          catch { /* Isolate optional consumers. */ }
        }
        handle?.receive(data);
      };
    };
    link.refresh(generation);
    return link;
  }
  return {
    accept,
    publishCursor: (x: number, y: number) => owner?.publish(x, y) ?? false,
    hideCursor: () => owner?.hide() ?? false,
    close() { closed = true; for (const link of links) link.close(); relay.close(); reset(); },
  };
}
