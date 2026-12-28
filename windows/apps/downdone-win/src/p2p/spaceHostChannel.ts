import { createSpaceCursorHost, type CursorLink, type CursorPolicy } from './spaceCursorHost.ts';
import { utf8Decode, utf8Encode, validateStunOnlyIceServers } from './crypto.ts';
import type { SpaceHostEvent, startSpaceHost } from './spaceHost.ts';

type Signal = Pick<Awaited<ReturnType<typeof startSpaceHost>>, 'offer' | 'sendIce'>;
type Channel = {
  pc: RTCPeerConnection;
  dc: RTCDataChannel;
  peerKey: string;
  receive: (event: Extract<SpaceHostEvent, { type: 'answer' | 'ice' }>) => void;
  timer: ReturnType<typeof setTimeout>;
  notified?: bigint;
  cursor?: CursorLink;
  cursorSupported?: boolean;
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

type MoveRequest = Pick<PageRequest, 'spaceId' | 'peerId' | 'peerKey'> & { operationJson: string };

export function isRevision(value: unknown): value is string {
  return typeof value === 'string' && /^(0|[1-9]\d{0,19})$/.test(value) &&
    BigInt(value) <= 18446744073709551615n;
}

const isOpId = (value: unknown): value is string =>
  typeof value === 'string' && value.trim().length > 0 &&
  !/[|\x00-\x1f\x7f]/.test(value) && utf8Encode(value).byteLength <= 128;

const relay = /\btyp\s+relay\b/i;

// Receives only events from startSpaceHost, which verifies signed answers against the join challenge.
export function hostCatalogChannels(
  spaceId: string, signal: Signal, page: (request: PageRequest) => Promise<string>,
  createPeer = (config: RTCConfiguration) => new RTCPeerConnection(config),
  move?: (request: MoveRequest) => Promise<string>,
  onCatalogChanged?: (revision: string) => void,
  zone?: (request: MoveRequest) => Promise<string>,
  change?: (request: ChangeRequest) => Promise<string>,
  cursorPolicy?: CursorPolicy,
) {
  const cursors = createSpaceCursorHost(spaceId, cursorPolicy);
  const channels = new Map<string, Channel>();
  let iceServers: RTCIceServer[] | undefined;
  function remove(id: string) {
    const old = channels.get(id);
    if (!old) return;
    channels.delete(id);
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
    const active = () => channels.get(peerId)?.pc === pc;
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
    channels.set(peerId, { pc, dc, peerKey, timer, notifyChain: Promise.resolve(), receive(event) {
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
      ch.cursor = cursors.accept(side, peerId, peerKey, generation,
        () => active() && ch.completed === true &&
          ch.cursorSupported === true && dc.readyState === 'open', pc.sctp?.maxMessageSize || 65536);
    };
    dc.onopen = () => clearTimeout(timer);
    dc.onclose = dc.onerror = stop;
    async function processFrame(data: ArrayBuffer) {
      if (!active()) return;
      if (dc.readyState !== 'open' || dc.bufferedAmount > 262144) return stop();
      const request = JSON.parse(utf8Decode(new Uint8Array(data)));
      const { type, revision, offset } = request;
      const maxBytes = Math.min(pc.sctp?.maxMessageSize || 65536, 65536);
      if (type === 'SPACE_MOVE') {
        if (!move || typeof request.operation !== 'string') return stop();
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
        return;
      }
      if (type === 'SPACE_ZONE_COMMAND') {
        if (!zone || catalogVersion !== 2 || !zoneCommandsAdvertised || typeof request.operation !== 'string' ||
            utf8Encode(request.operation).byteLength > 4096) return stop();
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
      const payload = utf8Encode(raw);
      if (payload.byteLength > maxBytes || dc.readyState !== 'open') return stop();
      const snapshot = JSON.parse(raw);
      if (snapshot.type !== 'SPACE_CATALOG_SNAPSHOT' || !isRevision(snapshot.revision)) return stop();
      if (version === 2 && (snapshot.catalog_version !== 2 || snapshot.space_id !== spaceId ||
          !isRevision(snapshot.access_generation) || !Array.isArray(snapshot.zones) ||
          (snapshot.zone_commands_version !== undefined && snapshot.zone_commands_version !== 1))) return stop();
      if (version === 1 && (snapshot.catalog_version === 2 || snapshot.zones !== undefined ||
          snapshot.zone_commands_version !== undefined)) return stop();
      const { next } = snapshot;
      if (next !== undefined && (!Number.isSafeInteger(next) || next <= snapshot.offset ||
          next > (version === 2 ? 40000 : 20000))) return stop();
      catalogVersion = version;
      // Offset zero starts a new snapshot, including a restart after a stale cursor.
      zoneCommandsAdvertised = snapshot.zone_commands_version === 1 &&
        (snapshot.offset === 0 || zoneCommandsAdvertised);
      continuation = next === undefined ? undefined :
        { revision: snapshot.revision, offset: next, generation: snapshot.access_generation };
      dc.send(payload);
      const channel = channels.get(peerId)!;
      const sent = BigInt(snapshot.revision);
      channel.catalogVersion = version;
      channel.cursorSupported = version === 2 && snapshot.cursor_version === 1 &&
        (snapshot.offset === 0 || channel.cursorSupported === true);
      if (!channel.cursorSupported) {
        channel.cursor?.close();
        channel.cursor = undefined;
      }
      if (next === undefined && version === 2) {
        channel.completed = true;
        channel.sentRevision = sent;
        channel.sentGeneration = snapshot.access_generation;
        channel.cursor?.refresh(snapshot.access_generation);
      } else {
        channel.completed = false;
        channel.sentRevision = undefined;
        channel.sentGeneration = undefined;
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
    cursors.close();
    iceServers = undefined;
    for (const id of channels.keys()) remove(id);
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
