import crypto from 'node:crypto';
import { EventEmitter } from 'node:events';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const UTF8_DECODER = new TextDecoder('utf-8', { fatal: true });

export const DEFAULT_MAX_MESSAGE_BYTES = 16 * 1024; // 16 KiB strict limit
export const DEFAULT_MAX_FRAGMENTS = 64;
export const DEFAULT_MAX_WRITABLE_BYTES = 256 * 1024; // 256 KiB backpressure ceiling
export const DEFAULT_PING_INTERVAL_MS = 30_000;
export const DEFAULT_CLOSE_DESTROY_MS = 250;

const VALID_STANDARD_CLOSE_CODES = new Set([1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011]);

/**
 * RFC 6455 §7.4.1 sendable close code validation.
 * Rejects reserved codes (1004, 1005, 1006, 1015, <1000, >=5000).
 */
export function isValidSendableCloseCode(code) {
  if (typeof code !== 'number' || !Number.isInteger(code)) return false;
  if (VALID_STANDARD_CLOSE_CODES.has(code)) return true;
  return code >= 3000 && code <= 4999;
}

function sanitizeCloseCode(code) {
  return isValidSendableCloseCode(code) ? code : 1000;
}

/**
 * Truncate string to at most `maxBytes` UTF-8 bytes without splitting any multi-byte character.
 */
function truncateUtf8Bytes(str, maxBytes) {
  const input = String(str || '');
  const full = Buffer.from(input, 'utf8');
  if (full.length <= maxBytes) return full;

  let bytes = 0;
  let endIndex = 0;
  for (const ch of input) {
    const chBytes = Buffer.byteLength(ch, 'utf8');
    if (bytes + chBytes > maxBytes) break;
    bytes += chBytes;
    endIndex += ch.length;
  }
  return Buffer.from(input.slice(0, endIndex), 'utf8');
}

function buildFrame(opcode, payloadBuf) {
  const payload = Buffer.isBuffer(payloadBuf) ? payloadBuf : Buffer.from(payloadBuf || '');
  const len = payload.length;
  let header;
  if (len < 126) {
    header = Buffer.allocUnsafe(2);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = len;
  } else if (len <= 0xffff) {
    header = Buffer.allocUnsafe(4);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.allocUnsafe(10);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 127;
    header.writeUInt32BE(Math.floor(len / 0x100000000), 2);
    header.writeUInt32BE(len >>> 0, 6);
  }
  return Buffer.concat([header, payload]);
}

function buildCloseFrame(code, reason = '') {
  const safeCode = sanitizeCloseCode(code);
  const reasonBuf = truncateUtf8Bytes(reason, 123);
  const payload = Buffer.allocUnsafe(2 + reasonBuf.length);
  payload.writeUInt16BE(safeCode, 0);
  reasonBuf.copy(payload, 2);
  return buildFrame(0x8, payload);
}

export class WebSocketConnection extends EventEmitter {
  /**
   * @param {import('node:net').Socket} socket
   * @param {object} options
   * @param {number} [options.maxMessageBytes]
   * @param {number} [options.maxFragments]
   * @param {number} [options.maxWritableBytes]
   * @param {number} [options.closeDestroyMs]
   * @param {string} [options.clientIp]
   */
  constructor(socket, options = {}) {
    super();
    this.socket = socket;
    this.maxMessageBytes = options.maxMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES;
    this.maxFragments = options.maxFragments ?? DEFAULT_MAX_FRAGMENTS;
    this.maxWritableBytes = options.maxWritableBytes ?? DEFAULT_MAX_WRITABLE_BYTES;
    this.closeDestroyMs = options.closeDestroyMs ?? DEFAULT_CLOSE_DESTROY_MS;
    this.maxBufferBytes = Math.max(this.maxMessageBytes * 4, 65_536);
    this.clientIp = options.clientIp || 'unknown';
    this.isAlive = true;
    this.closed = false;
    this._closeSent = false;
    this._buffer = Buffer.alloc(0);
    this._fragChunks = [];
    this._fragTotalLen = 0;
    this._inFragment = false;
    this._destroyTimer = null;

    socket.setNoDelay(true);

    socket.on('data', (chunk) => this._onData(chunk));
    socket.on('end', () => {
      if (!this.socket.destroyed) {
        this.socket.destroy();
      }
      this._finalizeClose(1006, 'SOCKET_ENDED');
    });
    socket.on('error', () => {
      if (!this.socket.destroyed) {
        this.socket.destroy();
      }
      this._finalizeClose(1006, 'SOCKET_ERROR');
    });
    socket.on('close', () => {
      // Clear force-destroy timer ONLY once the underlying TCP socket actually closes
      this._clearDestroyTimer();
      this._finalizeClose(1006, 'SOCKET_CLOSED');
    });
  }

  /**
   * Feed initial buffered bytes from HTTP upgrade `head`.
   * @param {Buffer} head
   */
  feedInitial(head) {
    if (head && head.length > 0) {
      this._onData(head);
    }
  }

  sendText(text) {
    if (this.closed || this._closeSent || this.socket.destroyed) return false;
    if (this.socket.writableLength > this.maxWritableBytes) {
      this.terminate(1008, 'SLOW_CONSUMER');
      return false;
    }
    const buf = Buffer.from(String(text), 'utf8');
    try {
      this.socket.write(buildFrame(0x1, buf));
      return true;
    } catch {
      this.terminate(1006, 'WRITE_ERROR');
      return false;
    }
  }

  sendJson(obj) {
    return this.sendText(JSON.stringify(obj));
  }

  ping(payload = Buffer.alloc(0)) {
    if (this.closed || this._closeSent || this.socket.destroyed) return false;
    const buf = Buffer.isBuffer(payload) ? payload.subarray(0, 125) : Buffer.from(payload).subarray(0, 125);
    try {
      this.socket.write(buildFrame(0x9, buf));
      return true;
    } catch {
      return false;
    }
  }

  pong(payload = Buffer.alloc(0)) {
    if (this.closed || this._closeSent || this.socket.destroyed) return false;
    const buf = Buffer.isBuffer(payload) ? payload.subarray(0, 125) : Buffer.from(payload).subarray(0, 125);
    try {
      this.socket.write(buildFrame(0xa, buf));
      return true;
    } catch {
      return false;
    }
  }

  close(code = 1000, reason = '') {
    if (this.closed && this._closeSent) return;
    const safeCode = sanitizeCloseCode(code);
    if (!this._closeSent && !this.socket.destroyed) {
      this._closeSent = true;
      try {
        this.socket.write(buildCloseFrame(safeCode, reason));
        this.socket.end();
      } catch {
        this.socket.destroy();
      }
      // Keep timer active even after _finalizeClose so half-open peers are genuinely destroyed
      this._scheduleForceDestroy();
    }
    this._finalizeClose(safeCode, reason);
  }

  terminate(code = 1006, reason = 'TERMINATED') {
    if (!this.socket.destroyed) {
      this.socket.destroy();
    }
    this._clearDestroyTimer();
    this._finalizeClose(code, reason);
  }

  _failProtocol(code, reason) {
    if (this.closed) return;
    this.emit('protocolError', { code, reason });
    this.close(code, reason);
  }

  _scheduleForceDestroy() {
    if (this._destroyTimer || this.socket.destroyed) return;
    this._destroyTimer = setTimeout(() => {
      this._destroyTimer = null;
      if (!this.socket.destroyed) {
        this.socket.destroy();
      }
    }, this.closeDestroyMs);
    this._destroyTimer.unref();
  }

  _clearDestroyTimer() {
    if (this._destroyTimer) {
      clearTimeout(this._destroyTimer);
      this._destroyTimer = null;
    }
  }

  _finalizeClose(code, reason) {
    if (this.closed) return;
    this.closed = true;
    this._buffer = Buffer.alloc(0);
    this._fragChunks = [];
    this._fragTotalLen = 0;
    this._inFragment = false;
    // Intentionally do NOT clear this._destroyTimer here; it is cleared only on
    // socket 'close' or terminate() so half-open sockets are guaranteed destroyed.
    this.emit('close', code, reason);
  }

  _onData(chunk) {
    if (this.closed || this._closeSent) return;
    this.isAlive = true;

    if (this._buffer.length + chunk.length > this.maxBufferBytes) {
      this._failProtocol(1009, 'MESSAGE_TOO_BIG');
      return;
    }

    this._buffer = this._buffer.length === 0 ? chunk : Buffer.concat([this._buffer, chunk]);
    this._parseLoop();
  }

  _parseLoop() {
    while (!this.closed && !this._closeSent && this._buffer.length >= 2) {
      const b0 = this._buffer[0];
      const b1 = this._buffer[1];

      const fin = (b0 & 0x80) !== 0;
      const rsv = b0 & 0x70;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let payloadLen = b1 & 0x7f;

      if (rsv !== 0) {
        this._failProtocol(1002, 'RSV_BITS_NONZERO');
        return;
      }

      // RFC 6455 §5.1: client-to-server frames MUST be masked
      if (!masked) {
        this._failProtocol(1002, 'UNMASKED_CLIENT_FRAME');
        return;
      }

      const isControl = (opcode & 0x08) !== 0;
      if (isControl && !fin) {
        this._failProtocol(1002, 'FRAGMENTED_CONTROL_FRAME');
        return;
      }

      let offset = 2;
      if (payloadLen === 126) {
        if (this._buffer.length < 4) return;
        payloadLen = this._buffer.readUInt16BE(2);
        offset = 4;
      } else if (payloadLen === 127) {
        if (this._buffer.length < 10) return;
        // RFC 6455 §5.2: the most significant bit of 64-bit length MUST be 0
        if ((this._buffer[2] & 0x80) !== 0) {
          this._failProtocol(1002, 'INVALID_LENGTH_MSB');
          return;
        }
        const high = this._buffer.readUInt32BE(2);
        const low = this._buffer.readUInt32BE(6);
        if (high !== 0 || low > this.maxMessageBytes) {
          this._failProtocol(1009, 'MESSAGE_TOO_BIG');
          return;
        }
        payloadLen = low;
        offset = 10;
      }

      if (isControl && payloadLen > 125) {
        this._failProtocol(1002, 'CONTROL_FRAME_TOO_BIG');
        return;
      }

      if (!isControl && payloadLen > this.maxMessageBytes) {
        this._failProtocol(1009, 'MESSAGE_TOO_BIG');
        return;
      }

      // Check continuation fragment count & cumulative byte limit BEFORE unmasking
      if (opcode === 0x0) {
        if (!this._inFragment) {
          this._failProtocol(1002, 'UNEXPECTED_CONTINUATION');
          return;
        }
        if (
          this._fragChunks.length + 1 > this.maxFragments ||
          this._fragTotalLen + payloadLen > this.maxMessageBytes
        ) {
          this._failProtocol(1009, 'MESSAGE_TOO_BIG');
          return;
        }
      }

      const totalFrameLen = offset + 4 + payloadLen;
      if (this._buffer.length < totalFrameLen) {
        // Wait for remaining payload bytes of this frame
        return;
      }

      const mask0 = this._buffer[offset];
      const mask1 = this._buffer[offset + 1];
      const mask2 = this._buffer[offset + 2];
      const mask3 = this._buffer[offset + 3];
      const payloadStart = offset + 4;

      const unmasked = Buffer.allocUnsafe(payloadLen);
      for (let i = 0; i < payloadLen; i += 1) {
        const m = (i & 3) === 0 ? mask0 : (i & 3) === 1 ? mask1 : (i & 3) === 2 ? mask2 : mask3;
        unmasked[i] = this._buffer[payloadStart + i] ^ m;
      }

      // Avoid retaining large underlying buffer slabs when fully consumed
      if (totalFrameLen === this._buffer.length) {
        this._buffer = Buffer.alloc(0);
      } else {
        this._buffer = this._buffer.subarray(totalFrameLen);
      }

      this._handleFrame(fin, opcode, unmasked);
    }
  }

  _handleFrame(fin, opcode, payload) {
    // Control frames
    if (opcode === 0x8) {
      let code = 1000;
      let reason = '';
      if (payload.length === 1) {
        this._failProtocol(1002, 'INVALID_CLOSE_PAYLOAD');
        return;
      }
      if (payload.length >= 2) {
        const rawCode = payload.readUInt16BE(0);
        // Never echo reserved/invalid close codes back on wire; normalize to 1000
        code = sanitizeCloseCode(rawCode);
        try {
          reason = UTF8_DECODER.decode(payload.subarray(2));
        } catch {
          this._failProtocol(1007, 'INVALID_UTF8');
          return;
        }
      }
      this.close(code, reason);
      return;
    }

    if (opcode === 0x9) {
      this.pong(payload);
      return;
    }

    if (opcode === 0xa) {
      this.isAlive = true;
      return;
    }

    // Data frames
    if (opcode === 0x2) {
      this._failProtocol(1003, 'BINARY_NOT_SUPPORTED');
      return;
    }

    if (opcode === 0x1) {
      if (this._inFragment) {
        this._failProtocol(1002, 'UNEXPECTED_NEW_DATA_FRAME');
        return;
      }
      if (fin) {
        this._emitTextPayload(payload);
      } else {
        this._inFragment = true;
        this._fragChunks = [payload];
        this._fragTotalLen = payload.length;
      }
      return;
    }

    if (opcode === 0x0) {
      if (!this._inFragment) {
        this._failProtocol(1002, 'UNEXPECTED_CONTINUATION');
        return;
      }
      if (
        this._fragChunks.length + 1 > this.maxFragments ||
        this._fragTotalLen + payload.length > this.maxMessageBytes
      ) {
        this._failProtocol(1009, 'MESSAGE_TOO_BIG');
        return;
      }
      this._fragChunks.push(payload);
      this._fragTotalLen += payload.length;
      if (fin) {
        const assembled = Buffer.concat(this._fragChunks, this._fragTotalLen);
        this._inFragment = false;
        this._fragChunks = [];
        this._fragTotalLen = 0;
        this._emitTextPayload(assembled);
      }
      return;
    }

    this._failProtocol(1002, 'UNKNOWN_OPCODE');
  }

  _emitTextPayload(buf) {
    let text;
    try {
      text = UTF8_DECODER.decode(buf);
    } catch {
      this._failProtocol(1007, 'INVALID_UTF8');
      return;
    }
    this.emit('message', text);
  }
}

function rejectUpgrade(socket, statusLine, extraHeaders = []) {
  if (socket.destroyed) return;
  const headers = [
    `HTTP/1.1 ${statusLine}`,
    'Connection: close',
    ...extraHeaders,
    '',
    '',
  ].join('\r\n');

  const timer = setTimeout(() => {
    if (!socket.destroyed) {
      socket.destroy();
    }
  }, DEFAULT_CLOSE_DESTROY_MS);
  timer.unref();
  socket.once('close', () => clearTimeout(timer));

  try {
    socket.write(headers);
    socket.end(() => {
      if (!socket.destroyed) {
        socket.destroy();
      }
    });
  } catch {
    socket.destroy();
  }
}

function isValidWsKey(key) {
  if (typeof key !== 'string') return false;
  const trimmed = key.trim();
  if (trimmed.length !== 24) return false;
  const decoded = Buffer.from(trimmed, 'base64');
  return decoded.length === 16 && decoded.toString('base64') === trimmed;
}

export class WebSocketServer extends EventEmitter {
  /**
   * @param {object} [options]
   * @param {string} [options.path]
   * @param {number} [options.maxMessageBytes]
   * @param {number} [options.maxFragments]
   * @param {number} [options.maxWritableBytes]
   * @param {number} [options.closeDestroyMs]
   * @param {number} [options.pingIntervalMs]
   */
  constructor(options = {}) {
    super();
    this.path = options.path ?? '/ws/v1/signal';
    this.maxMessageBytes = options.maxMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES;
    this.maxFragments = options.maxFragments ?? DEFAULT_MAX_FRAGMENTS;
    this.maxWritableBytes = options.maxWritableBytes ?? DEFAULT_MAX_WRITABLE_BYTES;
    this.closeDestroyMs = options.closeDestroyMs ?? DEFAULT_CLOSE_DESTROY_MS;
    this.pingIntervalMs = options.pingIntervalMs ?? DEFAULT_PING_INTERVAL_MS;
    /** @type {Set<WebSocketConnection>} */
    this.clients = new Set();
    this._pingTimer = null;

    if (this.pingIntervalMs > 0) {
      this._pingTimer = setInterval(() => this._pingSweep(), this.pingIntervalMs);
      this._pingTimer.unref();
    }
  }

  /**
   * Handle an HTTP 'upgrade' event.
   * @param {import('node:http').IncomingMessage} req
   * @param {import('node:net').Socket} socket
   * @param {Buffer} head
   * @param {{ clientIp: string, rateCheck?: () => { allowed: boolean, retryAfterMs: number } }} ctx
   */
  handleUpgrade(req, socket, head, ctx) {
    // Defensive error listener before any socket I/O to prevent uncaught socket errors
    const onUpgradeError = () => {
      if (!socket.destroyed) socket.destroy();
    };
    socket.on('error', onUpgradeError);

    const rawUrl = req.url || '/';
    const pathOnly = rawUrl.split('?')[0];
    if (pathOnly !== this.path) {
      rejectUpgrade(socket, '404 Not Found');
      return;
    }

    if (req.method !== 'GET') {
      rejectUpgrade(socket, '405 Method Not Allowed');
      return;
    }

    const upgrade = String(req.headers.upgrade || '').trim().toLowerCase();
    const connectionTokens = String(req.headers.connection || '')
      .split(',')
      .map((s) => s.trim().toLowerCase());
    const version = String(req.headers['sec-websocket-version'] || '').trim();
    const key = req.headers['sec-websocket-key'];

    if (
      upgrade !== 'websocket' ||
      !connectionTokens.includes('upgrade') ||
      version !== '13' ||
      !isValidWsKey(key)
    ) {
      rejectUpgrade(socket, '400 Bad Request');
      return;
    }

    if (ctx.rateCheck) {
      const rate = ctx.rateCheck();
      if (!rate.allowed) {
        const retrySec = Math.max(1, Math.ceil(rate.retryAfterMs / 1000));
        rejectUpgrade(socket, '429 Too Many Requests', [`Retry-After: ${retrySec}`]);
        return;
      }
    }

    const accept = crypto
      .createHash('sha1')
      .update(key.trim() + WS_GUID, 'utf8')
      .digest('base64');

    const response = [
      'HTTP/1.1 101 Switching Protocols',
      'Upgrade: websocket',
      'Connection: Upgrade',
      `Sec-WebSocket-Accept: ${accept}`,
      '',
      '',
    ].join('\r\n');

    try {
      socket.write(response);
    } catch {
      socket.destroy();
      return;
    }

    const conn = new WebSocketConnection(socket, {
      maxMessageBytes: this.maxMessageBytes,
      maxFragments: this.maxFragments,
      maxWritableBytes: this.maxWritableBytes,
      closeDestroyMs: this.closeDestroyMs,
      clientIp: ctx.clientIp,
    });
    // Swap out temporary upgrade error handler now that WebSocketConnection owns error handling
    socket.removeListener('error', onUpgradeError);

    this.clients.add(conn);
    conn.on('close', () => {
      this.clients.delete(conn);
    });

    this.emit('connection', conn, req);
    conn.feedInitial(head);
  }

  _pingSweep() {
    for (const ws of this.clients) {
      if (!ws.isAlive) {
        ws.terminate(1001, 'PING_TIMEOUT');
        continue;
      }
      ws.isAlive = false;
      ws.ping();
    }
  }

  closeAll() {
    if (this._pingTimer) {
      clearInterval(this._pingTimer);
      this._pingTimer = null;
    }
    for (const ws of this.clients) {
      ws.close(1001, 'SERVER_SHUTDOWN');
    }
    this.clients.clear();
  }
}
