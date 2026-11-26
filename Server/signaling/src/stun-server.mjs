import dgram from 'node:dgram';
import { pathToFileURL } from 'node:url';

const STUN_MAGIC_COOKIE = 0x2112a442;
const STUN_BINDING_REQUEST = 0x0001;
const STUN_BINDING_SUCCESS = 0x0101;
const ATTR_XOR_MAPPED_ADDRESS = 0x0020;

function parseIPv4(ip) {
  const parts = ip.split('.');
  if (parts.length !== 4) return null;
  const out = Buffer.allocUnsafe(4);
  for (let i = 0; i < 4; i += 1) {
    const n = Number(parts[i]);
    if (!Number.isInteger(n) || n < 0 || n > 255) return null;
    out[i] = n;
  }
  return out;
}

function parseIPv6(ip) {
  let addr = ip;
  const zoneIdx = addr.indexOf('%');
  if (zoneIdx !== -1) addr = addr.slice(0, zoneIdx);
  if (addr.startsWith('::ffff:')) {
    const v4 = parseIPv4(addr.slice(7));
    if (v4) return { family: 4, bytes: v4 };
  }
  const halves = addr.split('::');
  if (halves.length > 2) return null;
  const left = halves[0] ? halves[0].split(':') : [];
  const right = halves[1] ? halves[1].split(':') : [];
  if (halves.length === 1 && left.length !== 8) return null;
  const missing = 8 - (left.length + right.length);
  if (missing < 0) return null;
  const groups = halves.length === 2 ? [...left, ...Array(missing).fill('0'), ...right] : left;
  if (groups.length !== 8) return null;
  const out = Buffer.allocUnsafe(16);
  for (let i = 0; i < 8; i += 1) {
    const val = parseInt(groups[i], 16);
    if (!Number.isInteger(val) || val < 0 || val > 0xffff) return null;
    out.writeUInt16BE(val, i * 2);
  }
  return { family: 6, bytes: out };
}

export function buildStunBindingResponse(packet, rinfo) {
  if (!Buffer.isBuffer(packet) || packet.length < 20 || packet.length > 1280) {
    return null;
  }
  const msgType = packet.readUInt16BE(0);
  const msgLen = packet.readUInt16BE(2);
  const cookie = packet.readUInt32BE(4);
  if (msgType !== STUN_BINDING_REQUEST) return null;
  if (cookie !== STUN_MAGIC_COOKIE) return null;
  if (msgLen % 4 !== 0 || 20 + msgLen > packet.length) return null;

  let familyCode = 0x01;
  let addrBytes = null;
  if (rinfo.family === 'IPv4') {
    addrBytes = parseIPv4(rinfo.address);
  } else if (rinfo.family === 'IPv6') {
    const parsed = parseIPv6(rinfo.address);
    if (!parsed) return null;
    if (parsed.family === 4) {
      familyCode = 0x01;
      addrBytes = parsed.bytes;
    } else {
      familyCode = 0x02;
      addrBytes = parsed.bytes;
    }
  }
  if (!addrBytes) return null;

  const attrValueLen = 4 + addrBytes.length;
  const attrTotalLen = 4 + attrValueLen;
  const out = Buffer.allocUnsafe(20 + attrTotalLen);

  // STUN Header
  out.writeUInt16BE(STUN_BINDING_SUCCESS, 0);
  out.writeUInt16BE(attrTotalLen, 2);
  out.writeUInt32BE(STUN_MAGIC_COOKIE, 4);
  packet.copy(out, 8, 8, 20); // 12-byte Transaction ID

  // XOR-MAPPED-ADDRESS (0x0020)
  out.writeUInt16BE(ATTR_XOR_MAPPED_ADDRESS, 20);
  out.writeUInt16BE(attrValueLen, 22);
  out[24] = 0x00;
  out[25] = familyCode;
  out.writeUInt16BE((rinfo.port ^ (STUN_MAGIC_COOKIE >>> 16)) & 0xffff, 26);

  // XOR IPv4 with Magic Cookie, IPv6 with Magic Cookie || Transaction ID
  for (let i = 0; i < addrBytes.length; i += 1) {
    out[28 + i] = addrBytes[i] ^ packet[4 + i];
  }
  return out;
}

export function createStunServer(options = {}) {
  const socket = dgram.createSocket(options.type || 'udp4');
  socket.on('message', (msg, rinfo) => {
    const reply = buildStunBindingResponse(msg, rinfo);
    if (!reply) return;
    socket.send(reply, rinfo.port, rinfo.address, () => {});
  });

  return {
    socket,
    start(port = 3478, host = '0.0.0.0') {
      return new Promise((resolve, reject) => {
        const onErr = (err) => {
          socket.off('error', onErr);
          reject(err);
        };
        socket.once('error', onErr);
        socket.bind(port, host, () => {
          socket.off('error', onErr);
          resolve(socket.address());
        });
      });
    },
    stop() {
      return new Promise((resolve) => {
        try {
          socket.close(() => resolve());
        } catch {
          resolve();
        }
      });
    },
  };
}

const isMain = process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href;
if (isMain) {
  const host = process.env.STUN_HOST || '0.0.0.0';
  const port = Number(process.env.STUN_PORT || 3478);
  const stun = createStunServer({ type: host.includes(':') ? 'udp6' : 'udp4' });
  await stun.start(port, host);
  process.stdout.write(JSON.stringify({ level: 'info', event: 'stun_started', host, port }) + '\n');
  const shutdown = async () => {
    await stun.stop();
    process.exit(0);
  };
  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);
}
