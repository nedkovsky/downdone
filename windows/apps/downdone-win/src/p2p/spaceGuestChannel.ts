import { createCatalogReader, type SpaceCatalog } from '../../../../../Server/signaling/public/assets/space-catalog.js';
import { joinSpaceGuest } from './spaceGuest.ts';
import type { SpaceGuestEvent } from './spaceGuest.ts';

export { canMoveCard } from './spaceGuest.ts';

type MoveStatus = 'applied' | 'duplicate' | 'conflict' | 'denied';
export type { SpaceCatalog };
export type GuestChannelEvent =
  | { type: 'checking' | 'waitingForApproval' }
  | { type: 'admitted'; role: 'member' | 'viewer' }
  | { type: 'catalog'; catalog: SpaceCatalog }
  | { type: 'moveResult'; id: string; status: MoveStatus | 'timeout' }
  | { type: 'ended'; code: string };

function invalid(): never { throw new Error('Invalid catalog page'); }

export function catalogReader(
  send: (frame: Uint8Array<ArrayBuffer>) => void, publish: (snapshot: SpaceCatalog) => void,
  moveResult?: (id: string, status: MoveStatus) => void, spaceId?: string, maxFrameBytes?: number,
) {
  const reader = createCatalogReader(send, publish, spaceId, maxFrameBytes);
  return {
    currentItem: reader.currentItem,
    refresh: reader.refresh,
    read(data: unknown) {
      const page = reader.read(data) as { type?: string; id?: string; status?: MoveStatus } | undefined;
      if (page === undefined) return;
      if (page?.type !== 'SPACE_MOVE_RESULT' || typeof page.id !== 'string' || !page.status ||
          !['applied', 'duplicate', 'denied', 'conflict'].includes(page.status)) invalid();
      moveResult?.(page.id, page.status);
    },
  };
}

const relay = /\btyp\s+relay\b/i;

/** One admitted organizer, one reliable ordered catalog channel. No UI or disk persistence. */
export function connectSpaceGuest(
  link: string, name: string, pin: string, notify: (event: GuestChannelEvent) => void,
  createPeer = (config: RTCConfiguration) => new RTCPeerConnection(config),
  openSocket?: (url: string) => WebSocket,
) {
  let pc: RTCPeerConnection | undefined;
  let channel: RTCDataChannel | undefined;
  let reader: ReturnType<typeof catalogReader> | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let signing = false;
  let pendingMove: { id: string; timer: ReturnType<typeof setTimeout> } | undefined;
  let ended = false;
  let remoteReady = false;
  let queue = Promise.resolve();
  const early: RTCIceCandidateInit[] = [];
  const signal = joinSpaceGuest(link, name, pin, handle, openSocket);
  function end(code: string) {
    if (ended) return;
    ended = true;
    clearTimeout(timer);
    clearTimeout(pendingMove?.timer);
    pendingMove = undefined;
    early.length = 0;
    reader = undefined;
    channel?.close();
    pc?.close();
    signal.close();
    notify({ type: 'ended', code });
  }
  function watch() {
    clearTimeout(timer);
    timer = setTimeout(() => end('SPACE_SYNC_TIMEOUT'), 30000);
  }
  function accept(dc: RTCDataChannel) {
    if (ended || channel || dc.label !== 'downdone-space-v1' || !dc.ordered ||
        dc.maxRetransmits !== null || dc.maxPacketLifeTime !== null) {
      dc.close();
      return;
    }
    channel = dc;
    dc.binaryType = 'arraybuffer';
    const open = () => {
      if (ended || reader) return;
      reader = catalogReader(frame => {
        watch();
        dc.send(frame);
      }, catalog => {
        clearTimeout(timer);
        notify({ type: 'catalog', catalog });
      }, finishMove, signal.spaceId, pc?.sctp?.maxMessageSize || 65536);
      refresh();
    };
    dc.onopen = open;
    dc.onmessage = ({ data }) => {
      if (ended) return;
      try {
        if (!reader) invalid();
        reader.read(data);
      } catch { end('INVALID_CATALOG'); }
    };
    dc.onclose = () => end('CHANNEL_CLOSED');
    dc.onerror = () => end('CHANNEL_ERROR');
    if (dc.readyState === 'open') open();
  }
  function refresh() {
    try { reader?.refresh(); } catch { end('CHANNEL_ERROR'); }
  }
  function handle(event: SpaceGuestEvent) {
    if (ended) return;
    if (event.type === 'ended') return end(event.code);
    if (event.type === 'checking' || event.type === 'waitingForApproval') return notify(event);
    if (event.type === 'admitted') {
      watch();
      // joinSpaceGuest validates all ICE servers before emitting admission.
      const peer = createPeer({ iceServers: event.iceServers });
      pc = peer;
      peer.ondatachannel = e => accept(e.channel);
      peer.onconnectionstatechange = () => {
        if (peer.connectionState === 'failed' || peer.connectionState === 'closed') end('CONNECTION_FAILED');
      };
      peer.onicecandidate = ({ candidate }) => {
        if (ended || !candidate?.candidate || relay.test(candidate.candidate)) return;
        try { signal.sendIce(candidate); } catch { end('SIGNALING_ERROR'); }
      };
      return notify({ type: 'admitted', role: event.role });
    }
    queue = queue.then(async () => {
      if (ended || !pc) return;
      if (event.type === 'ice') {
        if (!event.candidate.candidate || relay.test(event.candidate.candidate)) return;
        if (remoteReady) await pc.addIceCandidate(event.candidate);
        else if (early.length < 64) early.push(event.candidate);
        else end('TOO_MANY_CANDIDATES');
      } else if (event.type === 'offer') {
        if (remoteReady || relay.test(event.sdp)) return end('INVALID_OFFER');
        await pc.setRemoteDescription({ type: 'offer', sdp: event.sdp });
        if (ended) return;
        remoteReady = true;
        for (const candidate of early.splice(0)) await pc.addIceCandidate(candidate);
        const answer = await pc.createAnswer();
        if (ended) return;
        await pc.setLocalDescription(answer);
        if (!ended && pc.localDescription) await signal.answer(pc.localDescription.sdp);
      }
    }).catch(() => end('NEGOTIATION_FAILED'));
  }
  function finishMove(id: string, status: MoveStatus | 'timeout') {
    if (ended || pendingMove?.id !== id) return;
    clearTimeout(pendingMove.timer);
    pendingMove = undefined;
    if (status !== 'applied') refresh();
    if (!ended) notify({ type: 'moveResult', id, status });
  }
  async function move(item: SpaceCatalog['items'][number], x: number, y: number) {
    if (ended || signing || pendingMove || channel?.readyState !== 'open' || !reader?.currentItem(item)) {
      throw new Error('Card is unavailable or a move is pending');
    }
    signing = true;
    try {
      const { id, frame } = await signal.signMove(item, x, y);
      if (ended || channel.readyState !== 'open' || !reader.currentItem(item)) throw new Error('Card changed');
      pendingMove = { id, timer: setTimeout(() => finishMove(id, 'timeout'), 10000) };
      try { channel.send(frame); } catch (error) {
        clearTimeout(pendingMove.timer);
        pendingMove = undefined;
        throw error;
      }
      return id;
    } finally {
      signing = false;
    }
  }
  return { close: () => end('CANCELLED'), refresh, move };
}
