import { utf8Decode, utf8Encode } from './crypto.ts';
import { joinSpaceGuest } from './spaceGuest.ts';
import type { SpaceGuestEvent } from './spaceGuest.ts';

export { canMoveCard } from './spaceGuest.ts';

type MoveStatus = 'applied' | 'duplicate' | 'conflict' | 'denied';
export interface SpaceCatalog {
  revision: string;
  space: { title: string; preferred_view: 'board' | 'list' };
  items: Array<Record<string, unknown> & { item_id: string }>;
}
export type GuestChannelEvent =
  | { type: 'checking' | 'waitingForApproval' }
  | { type: 'admitted'; role: 'member' | 'viewer' }
  | { type: 'catalog'; catalog: SpaceCatalog }
  | { type: 'moveResult'; id: string; status: MoveStatus | 'timeout' }
  | { type: 'ended'; code: string };

const maxItems = 20000;
const maxBytes = 64 * 1024 * 1024;
const maxRevision = 18446744073709551615n;

function invalid(): never { throw new Error('Invalid catalog page'); }

/** Offsets count source rows, including tombstones which aren't sent to the guest. */
export function catalogReader(
  send: (frame: Uint8Array<ArrayBuffer>) => void, publish: (snapshot: SpaceCatalog) => void,
  moveResult?: (id: string, status: MoveStatus) => void,
) {
  let current: SpaceCatalog | undefined;
  let latest: SpaceCatalog | undefined;
  let expected = 0;
  let bytes = 0;
  let restarts = 0;
  let committed = -1n;
  let wanted = -1n;
  let awaiting = false;
  const seen = new Set<string>();
  function request() {
    awaiting = true;
    send(utf8Encode(JSON.stringify({ type: 'SPACE_SYNC_REQUEST', ...(current && { revision: current.revision, offset: expected }) })));
  }
  return {
    currentItem(item: SpaceCatalog['items'][number]) {
      return !awaiting && latest?.items.includes(item) === true;
    },
    refresh() {
      if (!awaiting) request();
    },
    read(data: unknown) {
      if (!(data instanceof ArrayBuffer) || data.byteLength > 262144) invalid();
      const page = JSON.parse(utf8Decode(new Uint8Array(data)));
      if (page.type === 'SPACE_MOVE_RESULT') {
        if (typeof page.id !== 'string' || !['applied', 'duplicate', 'denied', 'conflict'].includes(page.status)) invalid();
        moveResult?.(page.id, page.status);
        return;
      }
      if (page.type === 'SPACE_CATALOG_CHANGED') {
        if (typeof page.revision !== 'string' || !/^(0|[1-9]\d{0,19})$/.test(page.revision) ||
            BigInt(page.revision) > maxRevision) invalid();
        if (BigInt(page.revision) > wanted) wanted = BigInt(page.revision);
        if (!awaiting && latest && page.base === String(committed) &&
            BigInt(page.revision) === committed + 1n && typeof page.replacement?.item_id === 'string') {
          const index = latest.items.findIndex(item => item.item_id === page.replacement.item_id);
          if (index >= 0) {
            const items = latest.items.slice();
            items[index] = page.replacement;
            committed = BigInt(page.revision);
            latest = { ...latest, revision: page.revision, items };
            publish(latest);
            return;
          }
        }
        if (wanted > committed && !awaiting) request();
        return;
      }
      if (!awaiting) invalid();
      bytes += data.byteLength;
      if (bytes > maxBytes) invalid();
      const { type, revision, offset, next, items, space } = page;
      if (type !== 'SPACE_CATALOG_SNAPSHOT' || typeof revision !== 'string' ||
          !/^(0|[1-9]\d{0,19})$/.test(revision) || BigInt(revision) > maxRevision || BigInt(revision) < committed ||
          !Array.isArray(items) || items.length > 250 || typeof space?.title !== 'string' ||
          !['board', 'list'].includes(space.preferred_view)) invalid();
      // A changed catalog causes the host to start over at zero instead of mixing pages.
      if (offset === 0) {
        if (current && (BigInt(revision) <= BigInt(current.revision) || ++restarts > 8)) invalid();
        current = { revision, space: { title: space.title, preferred_view: space.preferred_view }, items: [] };
        expected = 0;
        seen.clear();
      }
      if (!current || offset !== expected || revision !== current.revision || offset + items.length > maxItems ||
          current.space.title !== space.title || current.space.preferred_view !== space.preferred_view ||
          current.items.length + items.length > maxItems) invalid();
      for (const row of items) {
        if (typeof row?.item_id !== 'string' || !row.item_id || seen.has(row.item_id)) invalid();
        seen.add(row.item_id);
        current.items.push(row);
      }
      if (next !== undefined) {
        if (!Number.isSafeInteger(next) || next <= offset || next < offset + items.length || next > maxItems) invalid();
        expected = next;
        request();
        return;
      }
      const complete = current;
      current = undefined;
      if (BigInt(revision) < wanted) {
        if (++restarts > 8) invalid();
        request();
        return;
      }
      awaiting = false;
      expected = bytes = restarts = 0;
      committed = BigInt(revision);
      seen.clear();
      latest = complete;
      publish(complete);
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
      }, finishMove);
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
