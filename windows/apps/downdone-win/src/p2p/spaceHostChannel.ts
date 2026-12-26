import { utf8Decode, utf8Encode, validateStunOnlyIceServers } from './crypto.ts';
import type { SpaceHostEvent, startSpaceHost } from './spaceHost.ts';

type Signal = Pick<Awaited<ReturnType<typeof startSpaceHost>>, 'offer' | 'sendIce'>;
type Channel = {
  pc: RTCPeerConnection;
  dc: RTCDataChannel;
  receive: (event: Extract<SpaceHostEvent, { type: 'answer' | 'ice' }>) => void;
  timer: ReturnType<typeof setTimeout>;
};
export type PageRequest = {
  spaceId: string; peerId: string; peerKey: string; revision: string | null; offset: number; maxBytes: number;
};

const relay = /\btyp\s+relay\b/i;

// Receives only events from startSpaceHost, which verifies signed answers against the join challenge.
export function hostCatalogChannels(
  spaceId: string, signal: Signal, page: (request: PageRequest) => Promise<string>,
  createPeer = (config: RTCConfiguration) => new RTCPeerConnection(config),
) {
  const channels = new Map<string, Channel>();
  let iceServers: RTCIceServer[] | undefined;
  function remove(id: string) {
    const old = channels.get(id);
    if (!old) return;
    channels.delete(id);
    clearTimeout(old.timer);
    old.dc.close();
    old.pc.close();
  }
  function start(peerId: string, peerKey: string) {
    if (!iceServers) return;
    remove(peerId);
    const pc = createPeer({ iceServers });
    const dc = pc.createDataChannel('downdone-space-v1', { ordered: true });
    dc.binaryType = 'arraybuffer';
    let verified = false;
    let busy = false;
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
    channels.set(peerId, { pc, dc, timer, receive(event) {
      queue = queue.then(() => receive(event)).catch(stop);
    } });
    pc.onicecandidate = ({ candidate }) => {
      if (!active() || !candidate?.candidate || relay.test(candidate.candidate)) return;
      try { signal.sendIce(peerId, candidate); } catch { stop(); }
    };
    pc.onconnectionstatechange = () => {
      if (pc.connectionState === 'closed' || pc.connectionState === 'failed') stop();
    };
    pc.ondatachannel = e => e.channel.close();
    dc.onopen = () => clearTimeout(timer);
    dc.onclose = dc.onerror = stop;
    dc.onmessage = async ({ data }) => {
      if (!active()) return;
      if (!verified || busy || !(data instanceof ArrayBuffer) || data.byteLength > 4096 ||
          dc.bufferedAmount > 262144) return stop();
      busy = true;
      try {
        const request = JSON.parse(utf8Decode(new Uint8Array(data)));
        const { type, revision, offset } = request;
        if (type !== 'SPACE_SYNC_REQUEST') return stop();
        if (revision !== undefined || offset !== undefined) {
          if (typeof revision !== 'string' || !/^(0|[1-9]\d{0,19})$/.test(revision) ||
              !Number.isSafeInteger(offset) || offset < 0 || offset > 20000) return stop();
        }
        // Do not carry privileges or catalog data between requests, including continuation pages.
        const maxBytes = Math.min(pc.sctp?.maxMessageSize || 65536, 65536);
        const payload = utf8Encode(await page({ spaceId, peerId, peerKey, revision: revision ?? null,
          offset: offset ?? 0, maxBytes }));
        if (!active()) return;
        if (payload.byteLength > maxBytes || dc.readyState !== 'open') return stop();
        dc.send(payload);
      } catch { stop(); }
      finally { busy = false; }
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
  return { handle, close, remove };
}
