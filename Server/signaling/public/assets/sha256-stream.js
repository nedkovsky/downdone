/**
 * Pure JavaScript incremental streaming SHA-256 (FIPS 180-4).
 * Zero dependencies. Runs in Browser (Window & Dedicated Web Worker) and Node.js 20+.
 * Processes arbitrarily large multi-GB streams in constant O(1) memory.
 */

const K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);

const IV = new Uint32Array([
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
]);

const HEX_CHARS = '0123456789abcdef';

function toUint8Array(input) {
  if (input instanceof Uint8Array) {
    return input;
  }
  if (input instanceof ArrayBuffer) {
    return new Uint8Array(input);
  }
  if (ArrayBuffer.isView(input)) {
    return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
  }
  throw new TypeError('StreamingSHA256.update expects Uint8Array, ArrayBuffer, or ArrayBufferView');
}

export class StreamingSHA256 {
  constructor() {
    this._h = new Uint32Array(8);
    this._w = new Uint32Array(64);
    this._buf = new Uint8Array(64);
    this._bufLen = 0;
    this._totalBytes = 0n;
    this.reset();
  }

  reset() {
    this._h.set(IV);
    this._buf.fill(0);
    this._bufLen = 0;
    this._totalBytes = 0n;
    return this;
  }

  /**
   * Feed a chunk of bytes into the running SHA-256 state.
   * @param {Uint8Array | ArrayBuffer | ArrayBufferView} chunk
   */
  update(chunk) {
    const data = toUint8Array(chunk);
    const len = data.byteLength;
    if (len === 0) return this;

    this._totalBytes += BigInt(len);
    let offset = 0;

    if (this._bufLen > 0) {
      const needed = 64 - this._bufLen;
      if (len < needed) {
        this._buf.set(data, this._bufLen);
        this._bufLen += len;
        return this;
      }
      this._buf.set(data.subarray(0, needed), this._bufLen);
      this._compressBlock(this._h, this._buf, 0, this._w);
      this._bufLen = 0;
      offset = needed;
    }

    while (offset + 64 <= len) {
      this._compressBlock(this._h, data, offset, this._w);
      offset += 64;
    }

    if (offset < len) {
      this._buf.set(data.subarray(offset), 0);
      this._bufLen = len - offset;
    }

    return this;
  }

  /**
   * Compute the 32-byte digest without mutating internal state (safe to call repeatedly).
   * @returns {Uint8Array}
   */
  digest() {
    const h = new Uint32Array(this._h);
    const w = new Uint32Array(64);
    const padLen = this._bufLen < 56 ? 64 : 128;
    const tail = new Uint8Array(padLen);

    tail.set(this._buf.subarray(0, this._bufLen), 0);
    tail[this._bufLen] = 0x80;

    const totalBits = this._totalBytes << 3n;
    const view = new DataView(tail.buffer);
    view.setBigUint64(padLen - 8, totalBits, false);

    this._compressBlock(h, tail, 0, w);
    if (padLen === 128) {
      this._compressBlock(h, tail, 64, w);
    }

    const out = new Uint8Array(32);
    const outView = new DataView(out.buffer);
    for (let i = 0; i < 8; i += 1) {
      outView.setUint32(i * 4, h[i], false);
    }
    return out;
  }

  /**
   * Compute the lowercase 64-character hex digest without mutating internal state.
   * @returns {string}
   */
  digestHex() {
    const bytes = this.digest();
    let hex = '';
    for (let i = 0; i < bytes.length; i += 1) {
      const b = bytes[i];
      hex += HEX_CHARS[b >>> 4] + HEX_CHARS[b & 0x0f];
    }
    return hex;
  }

  _compressBlock(h, block, offset, w) {
    for (let i = 0; i < 16; i += 1) {
      const j = offset + i * 4;
      w[i] =
        ((block[j] << 24) |
          (block[j + 1] << 16) |
          (block[j + 2] << 8) |
          block[j + 3]) >>> 0;
    }

    for (let i = 16; i < 64; i += 1) {
      const w15 = w[i - 15];
      const w2 = w[i - 2];
      const s0 = ((w15 >>> 7) | (w15 << 25)) ^ ((w15 >>> 18) | (w15 << 14)) ^ (w15 >>> 3);
      const s1 = ((w2 >>> 17) | (w2 << 15)) ^ ((w2 >>> 19) | (w2 << 13)) ^ (w2 >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
    }

    let a = h[0];
    let b = h[1];
    let c = h[2];
    let d = h[3];
    let e = h[4];
    let f = h[5];
    let g = h[6];
    let hh = h[7];

    for (let i = 0; i < 64; i += 1) {
      const S1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7));
      const ch = (e & f) ^ (~e & g);
      const temp1 = (hh + S1 + ch + K[i] + w[i]) >>> 0;
      const S0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const temp2 = (S0 + maj) >>> 0;

      hh = g;
      g = f;
      f = e;
      e = (d + temp1) >>> 0;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) >>> 0;
    }

    h[0] = (h[0] + a) >>> 0;
    h[1] = (h[1] + b) >>> 0;
    h[2] = (h[2] + c) >>> 0;
    h[3] = (h[3] + d) >>> 0;
    h[4] = (h[4] + e) >>> 0;
    h[5] = (h[5] + f) >>> 0;
    h[6] = (h[6] + g) >>> 0;
    h[7] = (h[7] + hh) >>> 0;
  }
}
