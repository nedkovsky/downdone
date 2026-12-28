import {
  createDragHost,
  decodeDragPreview,
  isDragPreviewFrame,
  type DragGrant,
} from '../../../../../Server/signaling/public/assets/space-drag.js';
import { createSpaceCursorHost, type CursorLink, type CursorPolicy } from './spaceCursorHost.ts';
import { isDragToken } from './spaceGuest.ts';
import { utf8Decode, utf8Encode, validateStunOnlyIceServers } from './crypto.ts';
import type { SpaceHostEvent, startSpaceHost } from './spaceHost.ts';

type Signal = Pick<Awaited<ReturnType<typeof startSpaceHost>>, 'offer' | 'sendIce'>;
type Channel = {
  binding: string;
  pc: RTCPeerConnection;
  dc: RTCDataChannel;
  peerKey: string;
  receive: (event: Extract<SpaceHostEvent, { type: 'answer' | 'ice' }>) => void;
  timer: ReturnType<typeof setTimeout>;
  notified?: bigint;
  cursor?: CursorLink;
  cursorSupported?: boolean;
  dragSupported?: boolean;
  dragSubscribed?: boolean;
  lastPreview?: bigint;
  completed?: boolean;
  sentRevision?: bigint;
  sentGeneration?: string;
  catalogVersion?: 1 | 2;
  draining?: boolean;
  notifyChain: Promise<void>;
};
export type PageRequest = {
  spaceId: string; peerId: string; peerKey: string; revision: string | null; offset: number; maxBytes: number;
  catalogVersion?: 2; accessGeneration?: string;
};
export type ChangeRequest = {
  spaceId: string; peerId: string; peerKey: string; baseRevision: string; baseGeneration: string; maxBytes: number;
};
export type DragTargetRequest = {
  spaceId: string; peerId: string; peerKey: string; itemId: string; revision: string;
};
export type DragTargetInfo = {
  allowed: boolean; generation: string; expiresAtMs: number | null; version: string;
};
export type DragHostClock = {
  now(): number;
  schedule?: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>;
  cancel?: (id: ReturnType<typeof setTimeout>) => void;
};
export type DragPolicy = {
  target(request: DragTargetRequest): Promise<DragTargetInfo>;
  clock?: DragHostClock;
};

type MoveRequest = Pick<PageRequest, 'spaceId' | 'peerId' | 'peerKey'> & { operationJson: string };

export function isRevision(value: unknown): value is string {
  return typeof value === 'string' && /^(0|[1-9]\d{0,19})$/.test(value) &&
    BigInt(value) <= 18446744073709551615n;
}

const isOpId = (value: unknown): value is string =>
  typeof value === 'string' && value.trim().length > 0 &&
  !/[|\x00-\x1f\x7f]/.test(value) && utf8Encode(value).byteLength <= 128;

const relay = /\btyp\s+relay\b/i;

function extractTopLevelUint64(rawJson: string, key: string): string | null {
  let depth = 0;
  let inString = false;
  let escaped = false;
  const target = JSON.stringify(key);
  for (let i = 0; i < rawJson.length; i++) {
    const ch = rawJson[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch === '\\') {
        escaped = true;
      } else if (ch === '"') {
        inString = false;
      }
      continue;
    }
    if (ch === '{') {
      depth++;
    } else if (ch === '}') {
      depth--;
    } else if (ch === '"') {
      if (depth === 1 && rawJson.startsWith(target, i)) {
        let j = i + target.length;
        while (j < rawJson.length && /\s/.test(rawJson[j])) j++;
        if (rawJson[j] === ':') {
          j++;
          while (j < rawJson.length && /\s/.test(rawJson[j])) j++;
          const m = /^(0|[1-9]\d{0,19})(?=[,\s}])/.exec(rawJson.slice(j));
          if (m && isRevision(m[1])) return m[1];
          return null;
        }
      }
      inString = true;
    }
  }
  return null;
}

// Receives only events from startSpaceHost, which verifies signed answers against the join challenge.
export function hostCatalogChannels(
  spaceId: string, signal: Signal, page: (request: PageRequest) => Promise<string>,
  createPeer = (config: RTCConfiguration) => new RTCPeerConnection(config),
  move?: (request: MoveRequest) => Promise<string>,
  onCatalogChanged?: (revision: string) => void,
  zone?: (request: MoveRequest) => Promise<string>,
  change?: (request: ChangeRequest) => Promise<string>,
  cursorPolicy?: CursorPolicy,
  dragPolicy?: DragPolicy,
) {
  const cursors = createSpaceCursorHost(spaceId, cursorPolicy);
  const dragEnabled = Boolean(dragPolicy && cursorPolicy && move);
  const dragHost = createDragHost();
  const dragClockNow = dragPolicy?.clock?.now ?? (() => performance.now());
  const dragSchedule = dragPolicy?.clock?.schedule ?? ((fn: () => void, ms: number) => setTimeout(fn, ms));
  const dragCancel = dragPolicy?.clock?.cancel ?? ((id: ReturnType<typeof setTimeout>) => clearTimeout(id));
  const channels = new Map<string, Channel>();
  const bindingPeers = new Map<string, string>();
  let connectionSeq = 0;
  let activeDragGeneration: bigint | undefined;
  let dragRoomExpiry: bigint | undefined;
  let lastDragNow = 0n;
  let dragTimer: ReturnType<typeof setTimeout> | undefined;
  let dragTimerDeadline: bigint | undefined;
  let mutationChain = Promise.resolve();
  let iceServers: RTCIceServer[] | undefined;

  function dragNow(): bigint {
    const raw = dragClockNow();
    const floored = Number.isFinite(raw) && raw > 0 ? BigInt(Math.floor(raw)) : 0n;
    if (floored > lastDragNow) lastDragNow = floored;
    return lastDragNow;
  }

  function clearDragTimer() {
    if (dragTimer !== undefined) {
      dragCancel(dragTimer);
      dragTimer = undefined;
      dragTimerDeadline = undefined;
    }
  }

  function dragEvent(
    status: 'granted' | 'denied' | 'released',
    itemId: string,
    peerId: string,
    token: number,
    targetBinding?: string,
  ) {
    const payload = utf8Encode(JSON.stringify({
      type: 'SPACE_DRAG_EVENT',
      status,
      item_id: itemId,
      peer_id: peerId,
      token: String(token),
    }));
    if (status === 'denied') {
      const target = targetBinding ? channels.get(peerId) : undefined;
      if (!target || target.binding !== targetBinding || !target.dragSubscribed || target.dc.readyState !== 'open') {
        return;
      }
      if (target.dc.bufferedAmount > 262144) {
        remove(peerId);
        return;
      }
      try { target.dc.send(payload); } catch { remove(peerId); }
      return;
    }
    // remove() may synchronously broadcast a release. Finish delivering the
    // grant first so every observer sees the same reliable event order.
    const failed: string[] = [];
    for (const [id, ch] of channels) {
      if (!ch.dragSubscribed || ch.dc.readyState !== 'open') continue;
      if (ch.dc.bufferedAmount > 262144) {
        failed.push(id);
        continue;
      }
      try { ch.dc.send(payload); } catch { failed.push(id); }
    }
    for (const id of failed) remove(id);
  }

  function releaseDrag(grant: DragGrant) {
    const peerId = bindingPeers.get(grant.binding);
    bindingPeers.delete(grant.binding);
    if (peerId) {
      const ch = channels.get(peerId);
      if (ch && ch.binding === grant.binding) ch.lastPreview = undefined;
    }
    if (grant.target.kind === 'card' && peerId) {
      dragEvent('released', grant.target.id, peerId, grant.token);
    }
  }

  function scheduleDragTimer() {
    if (closed) {
      clearDragTimer();
      return;
    }
    const nextLease = dragHost.nextDeadline;
    if (nextLease === null) {
      clearDragTimer();
      return;
    }
    const next = dragRoomExpiry !== undefined && dragRoomExpiry < nextLease ? dragRoomExpiry : nextLease;
    if (dragTimer !== undefined && dragTimerDeadline !== undefined && dragTimerDeadline <= next) {
      return;
    }
    clearDragTimer();
    const now = dragNow();
    const delayMs = next > now ? Number(next - now) : 0;
    dragTimerDeadline = next;
    dragTimer = dragSchedule(() => {
      dragTimer = undefined;
      dragTimerDeadline = undefined;
      if (!closed) expireDrags(dragNow());
    }, delayMs);
  }

  function expireDrags(now: bigint) {
    const expired = dragRoomExpiry !== undefined && now >= dragRoomExpiry
      ? dragHost.clear()
      : dragHost.expire(now);
    for (const grant of expired) releaseDrag(grant);
    scheduleDragTimer();
  }

  function updateDragRoomExpiry(expiresAtMs: number | null) {
    if (expiresAtMs === null) {
      dragRoomExpiry = undefined;
      return;
    }
    if (!Number.isSafeInteger(expiresAtMs)) return;
    const remaining = Math.max(0, expiresAtMs - Date.now());
    dragRoomExpiry = dragNow() + BigInt(remaining);
  }

  function updateDragGeneration(genStr: string) {
    if (!isRevision(genStr)) return;
    const gen = BigInt(genStr);
    if (activeDragGeneration === gen) return;
    if (activeDragGeneration !== undefined && gen < activeDragGeneration) return;
    activeDragGeneration = gen;
    for (const grant of dragHost.clear()) releaseDrag(grant);
    for (const ch of channels.values()) {
      if (ch.sentGeneration !== genStr) {
        ch.dragSubscribed = false;
        ch.lastPreview = undefined;
      }
    }
    scheduleDragTimer();
  }

  function enqueueMutation(fn: () => Promise<void>): Promise<void> {
    const task = mutationChain.then(fn, fn);
    mutationChain = task.then(() => {}, () => {});
    return task;
  }

  function remove(id: string) {
    const old = channels.get(id);
    if (!old) return;
    channels.delete(id);
    for (const grant of dragHost.cancel(old.binding)) releaseDrag(grant);
    scheduleDragTimer();
    old.cursor?.close();
    clearTimeout(old.timer);
    old.dc.close();
    old.pc.close();
  }
  let latest = -1n;
  let closed = false;
  // Announce only a confirmed revision or a validated zone_delta v1 built by native policy.
  // Each peer must still pass native authorization. Never notify a channel before its first page.
  function sendPlain(peerId: string, channel: Channel, target: bigint) {
    const { dc } = channel;
    if (channels.get(peerId) !== channel || dc.readyState !== 'open' || dc.bufferedAmount > 262144) {
      return remove(peerId);
    }
    try {
      dc.send(utf8Encode(JSON.stringify({ type: 'SPACE_CATALOG_CHANGED', revision: String(target) })));
      channel.notified = target;
    } catch { remove(peerId); }
  }
  function announce(peerId: string, channel: Channel) {
    if (channel.notified === undefined || channel.notified >= latest) return;
    if (channel.draining) return;
    const { dc } = channel;
    if (dc.readyState !== 'open' || dc.bufferedAmount > 262144) return remove(peerId);
    const target = latest;
    const canDelta = change !== undefined &&
      channel.catalogVersion === 2 &&
      channel.completed === true &&
      channel.sentRevision !== undefined &&
      channel.sentGeneration !== undefined &&
      target === channel.sentRevision + 1n;
    if (!canDelta) {
      sendPlain(peerId, channel, target);
      return;
    }
    const baseRevision = String(channel.sentRevision);
    const baseGeneration = channel.sentGeneration!;
    const maxBytes = Math.min(channel.pc.sctp?.maxMessageSize || 65536, 65536);
    channel.draining = true;
    channel.notifyChain = channel.notifyChain.then(async () => {
      if (channels.get(peerId) !== channel || dc.readyState !== 'open') return;
      try {
        const raw = await change({
          spaceId, peerId, peerKey: channel.peerKey, baseRevision, baseGeneration, maxBytes,
        });
        if (channels.get(peerId) !== channel || dc.readyState !== 'open') return;
        const payload = utf8Encode(raw);
        let parsed: Record<string, unknown> | undefined;
        try { parsed = JSON.parse(raw); } catch { parsed = undefined; }
        if (payload.byteLength <= maxBytes &&
            parsed?.type === 'SPACE_CATALOG_CHANGED' &&
            isRevision(parsed.revision) &&
            parsed.zone_delta !== undefined &&
            parsed.base === baseRevision &&
            BigInt(parsed.revision) === target &&
            channel.completed === true &&
            channel.sentRevision === BigInt(baseRevision) &&
            channel.sentGeneration === baseGeneration) {
          dc.send(payload);
          channel.sentRevision = target;
          channel.notified = target;
        } else {
          const fallbackTarget = latest >= target ? latest : target;
          if (channel.notified === undefined || channel.notified < fallbackTarget) {
            sendPlain(peerId, channel, fallbackTarget);
          }
        }
      } catch {
        if (channels.get(peerId) === channel) remove(peerId);
        return;
      } finally {
        channel.draining = false;
      }
      if (channels.get(peerId) === channel && channel.notified !== undefined && channel.notified < latest) {
        announce(peerId, channel);
      }
    });
  }
  function notifyCatalogChanged(revision: unknown): boolean {
    if (closed || !isRevision(revision)) return false;
    const next = BigInt(revision);
    if (next <= latest) return false;
    latest = next;
    for (const [id, channel] of channels) announce(id, channel);
    return true;
  }
  function start(peerId: string, peerKey: string) {
    if (!iceServers) return;
    remove(peerId);
    const binding = `${peerId}:${++connectionSeq}`;
    const pc = createPeer({ iceServers });
    const dc = pc.createDataChannel('downdone-space-v1', { ordered: true });
    dc.binaryType = 'arraybuffer';
    let verified = false;
    let catalogVersion: 1 | 2 | undefined;
    let zoneCommandsAdvertised = false;
    let continuation: { revision: string; offset: number; generation?: string } | undefined;
    let queued = 0;
    let commands = Promise.resolve();
    let queue = Promise.resolve();
    const early: RTCIceCandidateInit[] = [];
    const active = () => channels.get(peerId)?.binding === binding;
    const stop = () => { if (active()) remove(peerId); };
    const timer = setTimeout(stop, 30000);

    async function receive(event: Extract<SpaceHostEvent, { type: 'answer' | 'ice' }>) {
      if (!active()) return;
      if (event.type === 'answer') {
        if (verified || relay.test(event.sdp)) return stop();
        await pc.setRemoteDescription({ type: 'answer', sdp: event.sdp });
        if (!active()) return;
        verified = true;
        for (const candidate of early.splice(0)) await pc.addIceCandidate(candidate);
      } else {
        if (!event.candidate.candidate || relay.test(event.candidate.candidate)) return;
        if (verified) await pc.addIceCandidate(event.candidate);
        else if (early.length < 64) early.push(event.candidate);
        else stop();
      }
    }
    channels.set(peerId, { binding, pc, dc, peerKey, timer, notifyChain: Promise.resolve(), receive(event) {
      queue = queue.then(() => receive(event)).catch(stop);
    } });
    pc.onicecandidate = ({ candidate }) => {
      if (!active() || !candidate?.candidate || relay.test(candidate.candidate)) return;
      try { signal.sendIce(peerId, candidate); } catch { stop(); }
    };
    pc.onconnectionstatechange = () => {
      if (pc.connectionState === 'closed' || pc.connectionState === 'failed') stop();
    };
    pc.ondatachannel = ({ channel: side }) => {
      const ch = channels.get(peerId);
      const generation = ch?.sentGeneration;
      if (!active() || !verified || !ch?.completed || !generation || !ch.cursorSupported || ch.cursor) {
        side.close();
        return;
      }
      ch.cursor = cursors.accept(
        side,
        peerId,
        peerKey,
        generation,
        () => active() && ch.completed === true && ch.cursorSupported === true && dc.readyState === 'open',
        pc.sctp?.maxMessageSize || 65536,
        {
          onGeneration: gen => updateDragGeneration(String(gen)),
          onDetach: () => {
            const cur = channels.get(peerId);
            if (!cur || cur.binding !== binding) return;
            cur.dragSubscribed = false;
            cur.lastPreview = undefined;
            for (const grant of dragHost.cancel(binding)) releaseDrag(grant);
            scheduleDragTimer();
          },
          onMessage: (data, info) => {
            if (!isDragPreviewFrame(data)) return false;
            if (!dragEnabled || closed || !active()) return true;
            const cur = channels.get(peerId);
            if (!cur || !cur.dragSubscribed || !cur.completed || cur.sentGeneration !== info.generation || info.role !== 'member') {
              return true;
            }
            if (info.expiresAtMs !== null) {
              updateDragRoomExpiry(info.expiresAtMs);
            }
            const now = dragNow();
            if (dragRoomExpiry !== undefined && now >= dragRoomExpiry) {
              expireDrags(now);
              return true;
            }
            if (data.byteLength > 1024 || (cur.lastPreview !== undefined && now < cur.lastPreview + 50n)) {
              return true;
            }
            const frame = decodeDragPreview(data);
            if (!frame) return true;
            const updated = dragHost.preview(binding, Number(frame.token), frame.seq, frame.x, frame.y, now);
            if (!updated) return true;
            cur.lastPreview = now;
            const relayBytes = utf8Encode(JSON.stringify({
              type: 'SPACE_DRAG_PREVIEW',
              token: frame.token,
              seq: String(frame.seq),
              x: String(frame.x),
              y: String(frame.y),
            }));
            for (const [otherId, otherCh] of channels) {
              if (otherId === peerId || !otherCh.dragSubscribed || !otherCh.completed ||
                  otherCh.sentGeneration !== info.generation) {
                continue;
              }
              otherCh.cursor?.sendUnordered(relayBytes);
            }
            scheduleDragTimer();
            return true;
          },
        },
      );
    };
    dc.onopen = () => clearTimeout(timer);
    dc.onclose = dc.onerror = stop;
    async function processFrame(data: ArrayBuffer) {
      if (!active()) return;
      if (dc.readyState !== 'open' || dc.bufferedAmount > 262144) return stop();
      const request = JSON.parse(utf8Decode(new Uint8Array(data)));
      const { type, revision, offset } = request;
      const maxBytes = Math.min(pc.sctp?.maxMessageSize || 65536, 65536);
      if (type === 'SPACE_DRAG_SUBSCRIBE') {
        const ch = channels.get(peerId);
        if (!dragEnabled || !ch || ch.catalogVersion !== 2 || !ch.completed || !ch.dragSupported || !ch.sentGeneration) {
          return;
        }
        if (BigInt(ch.sentGeneration) !== activeDragGeneration) return;
        ch.dragSubscribed = true;
        return;
      }
      if (type === 'SPACE_DRAG_CANCEL') {
        const ch = channels.get(peerId);
        if (!dragEnabled || !ch?.dragSubscribed) return;
        expireDrags(dragNow());
        if (typeof request.token === 'string') {
          const lease = dragHost.lease(binding);
          if (lease && request.token === String(lease.token)) {
            for (const grant of dragHost.cancel(binding)) releaseDrag(grant);
            scheduleDragTimer();
          }
        }
        return;
      }
      if (type === 'SPACE_DRAG_BEGIN') {
        const ch = channels.get(peerId);
        if (!dragEnabled || !ch?.dragSubscribed || !ch.completed) return;
        if (typeof request.item_id !== 'string' || !isOpId(request.item_id) || !isRevision(request.revision)) return;
        await enqueueMutation(async () => {
          const cur = channels.get(peerId);
          if (closed || !active() || !cur?.dragSubscribed || !cur.completed || !cur.sentGeneration) return;
          let info: DragTargetInfo;
          try {
            info = await dragPolicy!.target({
              spaceId, peerId, peerKey, itemId: request.item_id, revision: request.revision,
            });
          } catch {
            stop();
            return;
          }
          const still = channels.get(peerId);
          if (closed || !active() || !still?.dragSubscribed || !still.completed || !still.sentGeneration) return;
          if (info.expiresAtMs !== null) updateDragRoomExpiry(info.expiresAtMs);
          if (isRevision(info.generation) &&
              (activeDragGeneration === undefined || BigInt(info.generation) > activeDragGeneration)) {
            updateDragGeneration(info.generation);
          }
          const now = dragNow();
          const allowed = info.allowed === true &&
            info.generation === still.sentGeneration && BigInt(still.sentGeneration) === activeDragGeneration &&
            (info.expiresAtMs === null || Date.now() < info.expiresAtMs) &&
            still.dragSubscribed === true;
          const res = dragHost.begin(
            binding,
            allowed,
            { kind: 'card', id: request.item_id, parent: '' },
            info.version,
            now,
          );
          for (const exp of res.expired) releaseDrag(exp);
          if (res.value) {
            bindingPeers.set(binding, peerId);
            dragEvent('granted', request.item_id, peerId, res.value.token);
          } else {
            dragEvent('denied', request.item_id, peerId, 0, binding);
          }
          scheduleDragTimer();
        });
        return;
      }
      if (type === 'SPACE_MOVE') {
        if (!move || typeof request.operation !== 'string') return stop();
        await enqueueMutation(async () => {
          if (closed || !active() || dc.readyState !== 'open') return;
          const ch = channels.get(peerId);
          expireDrags(dragNow());
          let op: Record<string, unknown> | undefined;
          try { op = JSON.parse(request.operation) as Record<string, unknown>; } catch { op = undefined; }
          const opId = op && typeof op.op_id === 'string' && isOpId(op.op_id) ? op.op_id : undefined;
          const sendDeniedMove = (id: string) => {
            if (!active()) return;
            const reply = utf8Encode(JSON.stringify({ type: 'SPACE_MOVE_RESULT', id, status: 'denied' }));
            if (dc.readyState !== 'open' || reply.byteLength > Math.min(512, maxBytes)) stop();
            else {
              try { dc.send(reply); } catch { stop(); }
            }
          };
          if (request.drag_token !== undefined) {
            if (!opId) return stop();
            const targetId = op && typeof op.target_item_id === 'string' && op.target_item_id.length > 0
              ? op.target_item_id : null;
            const baseRev = extractTopLevelUint64(request.operation, 'base_item_revision');
            const opGen = extractTopLevelUint64(request.operation, 'access_generation');
            let payloadX = NaN;
            let payloadY = NaN;
            if (op && typeof op.payload_json === 'string') {
              try {
                const payload = JSON.parse(op.payload_json) as { board_position?: { x?: unknown; y?: unknown } };
                if (typeof payload?.board_position?.x === 'number' && typeof payload?.board_position?.y === 'number') {
                  payloadX = payload.board_position.x;
                  payloadY = payload.board_position.y;
                }
              } catch {}
            }
            const validFields = Boolean(
              op && op.action === 'move_item' && targetId && op.author_device_id === peerId &&
              baseRev !== null && opGen !== null &&
              Number.isFinite(payloadX) && Number.isFinite(payloadY) &&
              Math.abs(payloadX) <= 1e7 && Math.abs(payloadY) <= 1e7,
            );
            let fin: ReturnType<typeof dragHost.finish> | undefined;
            if (dragEnabled && ch?.dragSubscribed && ch.completed && isDragToken(request.drag_token)) {
              fin = dragHost.finish(
                binding,
                Number(request.drag_token),
                validFields ? { kind: 'card', id: targetId!, parent: '' } : null,
                validFields && opGen === ch.sentGeneration ? baseRev : null,
                payloadX,
                payloadY,
                dragNow(),
              );
              if (fin.released) {
                releaseDrag(fin.released);
                scheduleDragTimer();
              }
            }
            if (!validFields || opGen !== ch?.sentGeneration || !fin?.value) {
              sendDeniedMove(opId);
              return;
            }
          } else if (op && typeof op.target_item_id === 'string' && op.target_item_id.length > 0 &&
              dragHost.occupied({ kind: 'card', id: op.target_item_id, parent: '' })) {
            if (!opId) return stop();
            sendDeniedMove(opId);
            return;
          }
          // The device and key come from the authenticated channel. Preserve the
          // operation's JSON exactly, including UInt64 fields and signed payload.
          const result = JSON.parse(await move({ spaceId, peerId, peerKey, operationJson: request.operation }));
          const { id, status } = result;
          if (result.type !== 'SPACE_MOVE_RESULT' || typeof id !== 'string' || !id ||
              !['applied', 'duplicate', 'conflict', 'denied'].includes(status) ||
              (status === 'applied' && !isRevision(result.revision))) return stop();
          if (active()) {
            const reply = utf8Encode(JSON.stringify({ type: 'SPACE_MOVE_RESULT', id, status }));
            if (dc.readyState !== 'open' || reply.byteLength > Math.min(512, maxBytes)) stop();
            else {
              try { dc.send(reply); } catch { stop(); }
            }
          }
          // Even if the sender disconnected while the move was being committed,
          // notify remaining readers. Do not acknowledge a replaced connection.
          if (status === 'applied' && notifyCatalogChanged(result.revision)) {
            if (iceServers !== undefined) {
              try { onCatalogChanged?.(result.revision); } catch {}
            }
          }
        });
        return;
      }
      if (type === 'SPACE_ZONE_COMMAND') {
        if (!zone || catalogVersion !== 2 || !zoneCommandsAdvertised || typeof request.operation !== 'string' ||
            utf8Encode(request.operation).byteLength > 4096) return stop();
        await enqueueMutation(async () => {
          if (closed || !active() || dc.readyState !== 'open') return;
          expireDrags(dragNow());
          let op: Record<string, unknown> | undefined;
          try { op = JSON.parse(request.operation) as Record<string, unknown>; } catch { op = undefined; }
          if (op && typeof op.target_item_id === 'string' && op.target_item_id.length > 0 &&
              dragHost.occupied({ kind: 'card', id: op.target_item_id, parent: '' })) {
            if (typeof op.op_id !== 'string' || !isOpId(op.op_id)) return stop();
            const reply = utf8Encode(JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied' }));
            if (dc.readyState !== 'open' || reply.byteLength > Math.min(512, maxBytes)) stop();
            else {
              try { dc.send(reply); } catch { stop(); }
            }
            return;
          }
          // Preserve the operation's raw JSON string verbatim so signed UInt64
          // values and payload_json are never re-serialized through JS Number.
          const result = JSON.parse(await zone({ spaceId, peerId, peerKey, operationJson: request.operation }));
          const { id, status } = result;
          if (result.type !== 'SPACE_ZONE_RESULT' || !isOpId(id) ||
              !['applied', 'duplicate', 'conflict', 'denied'].includes(status) ||
              (status === 'denied' ? result.revision !== undefined : !isRevision(result.revision))) return stop();
          if (active()) {
            const payload = status === 'denied'
              ? { type: 'SPACE_ZONE_RESULT', id, status }
              : { type: 'SPACE_ZONE_RESULT', id, status, revision: result.revision };
            const reply = utf8Encode(JSON.stringify(payload));
            if (dc.readyState !== 'open' || reply.byteLength > Math.min(512, maxBytes)) stop();
            else {
              try { dc.send(reply); } catch { stop(); }
            }
          }
          // Send result before notifying the author, and still notify remaining
          // readers even if the author disconnected while the write committed.
          if (status === 'applied' && notifyCatalogChanged(result.revision)) {
            if (iceServers !== undefined) {
              try { onCatalogChanged?.(result.revision); } catch {}
            }
          }
        });
        return;
      }
      if (type !== 'SPACE_SYNC_REQUEST') return stop();
      const version = request.catalog_version === undefined ? 1 : request.catalog_version;
      if ((version !== 1 && version !== 2) || (catalogVersion !== undefined && catalogVersion !== version)) return stop();
      const generation = request.access_generation;
      if (revision !== undefined || offset !== undefined || generation !== undefined) {
        // Bind each cursor to the last page on this authenticated connection.
        if (!continuation || revision !== continuation.revision || offset !== continuation.offset ||
            generation !== continuation.generation) return stop();
      } else {
        const ch = channels.get(peerId);
        if (ch) {
          ch.completed = false;
          ch.sentRevision = undefined;
          ch.sentGeneration = undefined;
        }
      }
      const raw = await page({
        spaceId, peerId, peerKey, revision: revision ?? null, offset: offset ?? 0, maxBytes,
        ...(version === 2 && { catalogVersion: 2 as const, accessGeneration: generation }),
      });
      if (!active()) return;
      let payload = utf8Encode(raw);
      if (payload.byteLength > maxBytes || dc.readyState !== 'open') return stop();
      const snapshot = JSON.parse(raw);
      if (snapshot.type !== 'SPACE_CATALOG_SNAPSHOT' || !isRevision(snapshot.revision)) return stop();
      if (version === 2 && (snapshot.catalog_version !== 2 || snapshot.space_id !== spaceId ||
          !isRevision(snapshot.access_generation) || !Array.isArray(snapshot.zones) ||
          (snapshot.zone_commands_version !== undefined && snapshot.zone_commands_version !== 1) ||
          (snapshot.drag_version !== undefined && snapshot.drag_version !== 1))) return stop();
      if (version === 1 && (snapshot.catalog_version === 2 || snapshot.zones !== undefined ||
          snapshot.zone_commands_version !== undefined || snapshot.drag_version !== undefined)) return stop();
      const { next } = snapshot;
      if (next !== undefined && (!Number.isSafeInteger(next) || next <= snapshot.offset ||
          next > (version === 2 ? 40000 : 20000))) return stop();
      if (!dragEnabled && snapshot.drag_version !== undefined) {
        delete snapshot.drag_version;
        payload = utf8Encode(JSON.stringify(snapshot));
        if (payload.byteLength > maxBytes) return stop();
      }
      catalogVersion = version;
      // Offset zero starts a new snapshot, including a restart after a stale cursor.
      zoneCommandsAdvertised = snapshot.zone_commands_version === 1 &&
        (snapshot.offset === 0 || zoneCommandsAdvertised);
      continuation = next === undefined ? undefined :
        { revision: snapshot.revision, offset: next, generation: snapshot.access_generation };
      if (version === 2) updateDragGeneration(snapshot.access_generation);
      const channel = channels.get(peerId)!;
      const sent = BigInt(snapshot.revision);
      const prevGeneration = channel.sentGeneration;
      channel.catalogVersion = version;
      channel.cursorSupported = version === 2 && snapshot.cursor_version === 1 &&
        (snapshot.offset === 0 || channel.cursorSupported === true);
      channel.dragSupported = dragEnabled && channel.cursorSupported && snapshot.drag_version === 1 &&
        (snapshot.offset === 0 || channel.dragSupported === true);
      if (!channel.cursorSupported) {
        channel.cursor?.close();
        channel.cursor = undefined;
      }
      if (!channel.dragSupported) {
        channel.dragSubscribed = false;
        channel.lastPreview = undefined;
        for (const grant of dragHost.cancel(binding)) releaseDrag(grant);
        scheduleDragTimer();
      }
      if (next === undefined && version === 2) {
        if (prevGeneration !== undefined && prevGeneration !== snapshot.access_generation) {
          channel.dragSubscribed = false;
          channel.lastPreview = undefined;
        }
        channel.completed = true;
        channel.sentRevision = sent;
        channel.sentGeneration = snapshot.access_generation;
      } else {
        channel.completed = false;
        channel.sentRevision = undefined;
        channel.sentGeneration = undefined;
      }
      dc.send(payload);
      if (next === undefined && version === 2) {
        channel.cursor?.refresh(snapshot.access_generation);
      }
      if (channel.notified === undefined || sent > channel.notified) channel.notified = sent;
      announce(peerId, channel);
    }
    dc.onmessage = ({ data }) => {
      if (!active()) return;
      if (!verified || !(data instanceof ArrayBuffer) || data.byteLength > 4096 || queued >= 16) return stop();
      // A move and a resync may cross in flight. Preserve wire ordering while
      // bounding the number of outstanding frames per connection.
      queued++;
      commands = commands.then(() => processFrame(data)).catch(stop).finally(() => { queued--; });
      return commands;
    };
    queue = pc.createOffer().then(async offer => {
      if (!active()) return;
      await pc.setLocalDescription(offer);
      if (!active()) return;
      const sdp = pc.localDescription?.sdp;
      if (!sdp || relay.test(sdp)) return stop();
      signal.offer(peerId, sdp);
    }).catch(stop);
  }

  function close() {
    closed = true;
    clearDragTimer();
    for (const grant of dragHost.clear()) releaseDrag(grant);
    cursors.close();
    iceServers = undefined;
    for (const id of [...channels.keys()]) remove(id);
  }
  function handle(event: SpaceHostEvent) {
    switch (event.type) {
      case 'ready':
        iceServers = event.iceServers.length ? validateStunOnlyIceServers(event.iceServers) : [];
        break;
      case 'admitted': start(event.peerId, event.publicKeyB64); break;
      case 'answer': case 'ice': channels.get(event.peerId)?.receive(event); break;
      case 'left': remove(event.peerId); break;
      case 'ended': close(); break;
    }
  }
  return { handle, close, remove, notifyCatalogChanged, publishCursor: cursors.publishCursor, hideCursor: cursors.hideCursor };
}
