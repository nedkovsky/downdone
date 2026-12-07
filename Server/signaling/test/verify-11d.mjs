import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { createSignalingServer, parseIceServers } from '../src/server.mjs';
import { sha256Buffer, computeHmacHex } from '../src/session-store.mjs';
import { StreamingSHA256 } from '../public/assets/sha256-stream.js';
import { ZipStreamWriter } from '../public/assets/zip-stream.js';
import {
  DIR_RECEIVER_TO_SENDER,
  DIR_SENDER_TO_RECEIVER,
  MODE_INITIAL,
  MODE_RESUME,
  MSG_HELLO_RECEIVER,
  MSG_HELLO_SENDER,
  SessionCipher,
  base64UrlEncode,
  computeAuthMessage,
  computeSignalingResumeProof,
  computeTranscriptHash,
  decodeChunkInner,
  decodeHello,
  deriveHandshakeKeys,
  deriveResumeAuthKey,
  encodeChunkInner,
  encodeHello,
  extractDtlsFingerprint,
  generateEphemeralKeyPair,
  parseShareLink,
  randomBytes,
  validateManifest,
  verifyAuthMessage,
} from '../public/assets/share-crypto.js';

const THIS_DIR = path.dirname(fileURLToPath(import.meta.url));
const PUBLIC_DIR = path.resolve(THIS_DIR, '..', 'public');

// ---------------------------------------------------------------------------
// Helpers: HTTP & Minimal WS Client
// ---------------------------------------------------------------------------
function httpRequest(port, method, reqPath, { headers = {}, body = null } = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method, path: reqPath, headers }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        const buf = Buffer.concat(chunks);
        resolve({
          status: res.statusCode,
          headers: res.headers,
          body: buf.toString('utf8'),
          raw: buf,
        });
      });
    });
    req.on('error', reject);
    if (body !== null) req.write(body);
    req.end();
  });
}

class MiniWs {
  constructor(socket, initialBuf) {
    this.socket = socket;
    this.messages = [];
    this.waiters = [];
    this._buf = Buffer.alloc(0);
    socket.on('data', (c) => this._onData(c));
    if (initialBuf?.length) this._onData(initialBuf);
  }

  static connect(port, wsPath = '/ws/v1/signal') {
    return new Promise((resolve, reject) => {
      const key = crypto.randomBytes(16).toString('base64');
      const socket = net.createConnection({ host: '127.0.0.1', port }, () => {
        socket.write(
          [
            `GET ${wsPath} HTTP/1.1`,
            `Host: 127.0.0.1:${port}`,
            'Upgrade: websocket',
            'Connection: Upgrade',
            `Sec-WebSocket-Key: ${key}`,
            'Sec-WebSocket-Version: 13',
            '',
            '',
          ].join('\r\n'),
        );
      });
      let acc = Buffer.alloc(0);
      const onData = (chunk) => {
        acc = Buffer.concat([acc, chunk]);
        const idx = acc.indexOf('\r\n\r\n');
        if (idx === -1) return;
        socket.removeListener('data', onData);
        const statusLine = acc.subarray(0, idx).toString('utf8').split('\r\n')[0];
        if (!statusLine.includes(' 101 ')) {
          socket.destroy();
          reject(new Error(`WS upgrade failed: ${statusLine}`));
          return;
        }
        resolve(new MiniWs(socket, acc.subarray(idx + 4)));
      };
      socket.on('data', onData);
      socket.once('error', reject);
    });
  }

  sendJson(obj) {
    const payload = Buffer.from(JSON.stringify(obj), 'utf8');
    const len = payload.length;
    const parts = [];
    if (len < 126) {
      parts.push(Buffer.from([0x81, 0x80 | len]));
    } else {
      const h = Buffer.allocUnsafe(4);
      h[0] = 0x81;
      h[1] = 0x80 | 126;
      h.writeUInt16BE(len, 2);
      parts.push(h);
    }
    const mask = crypto.randomBytes(4);
    const masked = Buffer.allocUnsafe(len);
    for (let i = 0; i < len; i += 1) masked[i] = payload[i] ^ mask[i & 3];
    parts.push(mask, masked);
    this.socket.write(Buffer.concat(parts));
  }

  nextJson(timeoutMs = 2000) {
    if (this.messages.length > 0) return Promise.resolve(this.messages.shift());
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('WS timeout')), timeoutMs);
      this.waiters.push((m) => {
        clearTimeout(timer);
        resolve(m);
      });
    });
  }

  close() {
    this.socket.destroy();
  }

  _onData(chunk) {
    this._buf = Buffer.concat([this._buf, chunk]);
    while (this._buf.length >= 2) {
      const opcode = this._buf[0] & 0x0f;
      let len = this._buf[1] & 0x7f;
      let off = 2;
      if (len === 126) {
        if (this._buf.length < 4) return;
        len = this._buf.readUInt16BE(2);
        off = 4;
      } else if (len === 127) {
        if (this._buf.length < 10) return;
        len = Number(this._buf.readBigUInt64BE(2));
        off = 10;
      }
      if (this._buf.length < off + len) return;
      const payload = this._buf.subarray(off, off + len);
      this._buf = this._buf.subarray(off + len);
      if (opcode === 0x1) {
        const parsed = JSON.parse(payload.toString('utf8'));
        if (this.waiters.length > 0) this.waiters.shift()(parsed);
        else this.messages.push(parsed);
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Test Runner
// ---------------------------------------------------------------------------
let passed = 0;
let failed = 0;

async function runTest(name, fn) {
  try {
    await fn();
    passed += 1;
    console.log(`PASS  ${name}`);
  } catch (err) {
    failed += 1;
    console.error(`FAIL  ${name}`);
    console.error(`      ${err?.stack || err}`);
  }
}

function makeSampleSdp(fpLine) {
  return [
    'v=0',
    'o=- 4611731400430051336 2 IN IP4 127.0.0.1',
    's=-',
    't=0 0',
    'm=application 9 UDP/DTLS/SCTP webrtc-datachannel',
    'c=IN IP4 0.0.0.0',
    fpLine,
    'a=setup:actpass',
    'a=mid:0',
    'a=sctp-port:5000',
    '',
  ].join('\r\n');
}

// ---------------------------------------------------------------------------
// 1. StreamingSHA256 Tests
// ---------------------------------------------------------------------------
await runTest('1. StreamingSHA256 matches Node crypto on 0B, block-boundary, and 5 MiB multi-chunk inputs', async () => {
  // 0-byte empty input
  const emptyHasher = new StreamingSHA256();
  const expectedEmpty = crypto.createHash('sha256').digest('hex');
  assert.equal(emptyHasher.digestHex(), expectedEmpty);
  assert.equal(emptyHasher.digestHex(), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');

  // Block boundary lengths (including 55, 56, 63, 64, 65, 119, 120, 128, 129)
  for (const size of [1, 3, 55, 56, 63, 64, 65, 119, 120, 128, 129, 1024]) {
    const data = crypto.randomBytes(size);
    const h = new StreamingSHA256();
    h.update(data);
    const expected = crypto.createHash('sha256').update(data).digest('hex');
    assert.equal(h.digestHex(), expected, `Mismatch for size=${size}`);
    // Calling digestHex twice must remain idempotent
    assert.equal(h.digestHex(), expected, `Non-idempotent digest for size=${size}`);
  }

  // 5 MiB input fed in irregular chunk sizes
  const bigSize = 5 * 1024 * 1024;
  const bigBuf = crypto.randomBytes(bigSize);
  const expectedBig = crypto.createHash('sha256').update(bigBuf).digest('hex');

  const streamHasher = new StreamingSHA256();
  const chunkPattern = [13, 64, 65, 4097, 65536, 131071, 262144];
  let offset = 0;
  let step = 0;
  while (offset < bigSize) {
    const len = Math.min(chunkPattern[step % chunkPattern.length], bigSize - offset);
    streamHasher.update(bigBuf.subarray(offset, offset + len));
    offset += len;
    step += 1;
  }
  assert.equal(streamHasher.digestHex(), expectedBig, '5 MiB multi-chunk SHA-256 mismatch');

  // Reset and reuse
  streamHasher.reset();
  streamHasher.update(Buffer.from('DownDone-P2P-v1'));
  assert.equal(
    streamHasher.digestHex(),
    crypto.createHash('sha256').update('DownDone-P2P-v1').digest('hex'),
  );
});

// ---------------------------------------------------------------------------
// 2. share-crypto.js: DTLS Fingerprint Strict Validation
// ---------------------------------------------------------------------------
await runTest('2. extractDtlsFingerprint enforces exactly 1 unique sha-256 fingerprint (rejects 0, multi, non-sha256, malformed)', async () => {
  const fpHexUpper = Array.from({ length: 32 }, (_, i) => i.toString(16).padStart(2, '0').toUpperCase()).join(':');
  const fpHexLower = fpHexUpper.toLowerCase();
  const fpHexOther = Array.from({ length: 32 }, (_, i) => (255 - i).toString(16).padStart(2, '0')).join(':');

  // Valid uppercase hex normalized to lowercase
  assert.equal(
    extractDtlsFingerprint(makeSampleSdp(`a=fingerprint:SHA-256 ${fpHexUpper}`)),
    `sha-256 ${fpHexLower}`,
  );

  // Duplicate IDENTICAL fingerprint across two lines is allowed (still 1 unique)
  const dupSameSdp = makeSampleSdp(`a=fingerprint:sha-256 ${fpHexUpper}\r\na=fingerprint:sha-256 ${fpHexLower}`);
  assert.equal(extractDtlsFingerprint(dupSameSdp), `sha-256 ${fpHexLower}`);

  // 0 fingerprints -> rejected
  assert.throws(() => extractDtlsFingerprint('v=0\r\nm=application 9 UDP/DTLS/SCTP\r\n'), /Expected exactly 1/);

  // 2 distinct fingerprints -> rejected
  const twoDiffSdp = makeSampleSdp(`a=fingerprint:sha-256 ${fpHexLower}\r\na=fingerprint:sha-256 ${fpHexOther}`);
  assert.throws(() => extractDtlsFingerprint(twoDiffSdp), /Expected exactly 1/);

  // Non-sha-256 (sha-1, sha-512) -> rejected
  assert.throws(
    () => extractDtlsFingerprint(makeSampleSdp(`a=fingerprint:sha-1 ${fpHexLower.slice(0, 59)}`)),
    /Non-sha-256/,
  );
  assert.throws(
    () => extractDtlsFingerprint(makeSampleSdp(`a=fingerprint:sha-512 ${fpHexLower}:${fpHexLower}`)),
    /Non-sha-256/,
  );

  // Malformed (too short, bad hex, trailing space, uppercase attribute name)
  assert.throws(() => extractDtlsFingerprint(makeSampleSdp('a=fingerprint:sha-256 aa:bb:cc')), /malformed/i);
  assert.throws(
    () => extractDtlsFingerprint(makeSampleSdp(`a=fingerprint:sha-256 ${fpHexLower} `)),
    /malformed/i,
  );
  assert.throws(
    () => extractDtlsFingerprint(makeSampleSdp(`a=FINGERPRINT:sha-256 ${fpHexLower}`)),
    /Malformed/,
  );
});

// ---------------------------------------------------------------------------
// 3. share-crypto.js: Initial (mode=1) & Resume (mode=2) Handshakes + resumeAuthKey
// ---------------------------------------------------------------------------
await runTest('3. share-crypto.js initial (mode=1) & resume (mode=2) handshakes and resumeAuthKey match Node crypto', async () => {
  const sessionIdBytes = randomBytes(16);
  const secretBytes = randomBytes(32);
  const resumeTokenBytes = randomBytes(32);

  // Link parser round-trip
  const sessionIdStr = base64UrlEncode(sessionIdBytes);
  const secretStr = base64UrlEncode(secretBytes);
  const parsedLink = parseShareLink(`/s/${sessionIdStr}`, `#${secretStr}`);
  assert.equal(parsedLink.sessionId, sessionIdStr);
  assert.deepEqual(parsedLink.sessionIdBytes, sessionIdBytes);
  assert.deepEqual(parsedLink.secretBytes, secretBytes);
  assert.throws(() => parseShareLink(`/s/${sessionIdStr}`, ''), /MISSING_SECRET/);
  assert.throws(() => parseShareLink('/s/short', `#${secretStr}`), /INVALID_SESSION_ID/);

  // Verify deriveResumeAuthKey & computeSignalingResumeProof against Node crypto
  const nonce = crypto.randomBytes(32).toString('hex');
  const expectedResumeAuthKey = crypto
    .createHash('sha256')
    .update(Buffer.concat([Buffer.from('downdone-p2p-v1-signal-resume', 'utf8'), Buffer.from(resumeTokenBytes)]))
    .digest();
  const actualResumeAuthKey = await deriveResumeAuthKey(resumeTokenBytes);
  assert.deepEqual(Buffer.from(actualResumeAuthKey), expectedResumeAuthKey);

  const expectedProof = computeHmacHex(expectedResumeAuthKey, nonce);
  const actualProof = await computeSignalingResumeProof(resumeTokenBytes, nonce);
  assert.equal(actualProof, expectedProof);

  const fpSender = extractDtlsFingerprint(
    makeSampleSdp(`a=fingerprint:sha-256 ${Array.from({ length: 32 }, (_, i) => ((i + 1) & 0xff).toString(16).padStart(2, '0')).join(':')}`),
  );
  const fpReceiver = extractDtlsFingerprint(
    makeSampleSdp(`a=fingerprint:sha-256 ${Array.from({ length: 32 }, (_, i) => ((i + 99) & 0xff).toString(16).padStart(2, '0')).join(':')}`),
  );

  // Test BOTH mode=1 (initial) and mode=2 (resume)
  for (const mode of [MODE_INITIAL, MODE_RESUME]) {
    const senderEph = await generateEphemeralKeyPair();
    const receiverEph = await generateEphemeralKeyPair();
    assert.equal(senderEph.privateKey.extractable, false, 'Ephemeral privateKey must be non-extractable');
    assert.equal(receiverEph.privateKey.extractable, false, 'Ephemeral privateKey must be non-extractable');

    const nonceS = randomBytes(32);
    const nonceR = randomBytes(32);

    const helloSBytes = encodeHello({
      type: MSG_HELLO_SENDER,
      mode,
      publicKeyBytes: senderEph.publicKeyBytes,
      nonce: nonceS,
    });
    const helloRBytes = encodeHello({
      type: MSG_HELLO_RECEIVER,
      mode,
      publicKeyBytes: receiverEph.publicKeyBytes,
      nonce: nonceR,
    });
    assert.equal(helloSBytes.byteLength, 100);
    assert.equal(helloRBytes.byteLength, 100);

    const decodedS = decodeHello(helloSBytes, MSG_HELLO_SENDER);
    const decodedR = decodeHello(helloRBytes, MSG_HELLO_RECEIVER);

    const transcriptS = await computeTranscriptHash({
      sessionIdBytes,
      mode,
      fpSender,
      fpReceiver,
      pubSender: senderEph.publicKeyBytes,
      pubReceiver: decodedR.publicKeyBytes,
      nonceSender: nonceS,
      nonceReceiver: decodedR.nonce,
    });
    const transcriptR = await computeTranscriptHash({
      sessionIdBytes,
      mode,
      fpSender,
      fpReceiver,
      pubSender: decodedS.publicKeyBytes,
      pubReceiver: receiverEph.publicKeyBytes,
      nonceSender: decodedS.nonce,
      nonceReceiver: nonceR,
    });
    assert.deepEqual(transcriptS, transcriptR);

    const senderKeys = await deriveHandshakeKeys({
      mode,
      sessionIdBytes,
      secretBytes,
      resumeTokenBytes: mode === MODE_RESUME ? resumeTokenBytes : null,
      localPrivateKey: senderEph.privateKey,
      remotePublicKeyBytes: decodedR.publicKeyBytes,
      transcriptHash: transcriptS,
    });
    const receiverKeys = await deriveHandshakeKeys({
      mode,
      sessionIdBytes,
      secretBytes,
      resumeTokenBytes: mode === MODE_RESUME ? resumeTokenBytes : null,
      localPrivateKey: receiverEph.privateKey,
      remotePublicKeyBytes: decodedS.publicKeyBytes,
      transcriptHash: transcriptR,
    });

    assert.equal(senderKeys.sessionKey.extractable, false, 'sessionKey must be non-extractable');
    assert.equal(receiverKeys.sessionKey.extractable, false, 'sessionKey must be non-extractable');

    const authS = await computeAuthMessage(senderKeys.authKey, transcriptS, 'sender');
    const authR = await computeAuthMessage(receiverKeys.authKey, transcriptR, 'receiver');
    assert.equal(authS.byteLength, 33);
    assert.equal(authR.byteLength, 33);

    assert.equal(await verifyAuthMessage(receiverKeys.authKey, transcriptR, 'sender', authS), true);
    assert.equal(await verifyAuthMessage(senderKeys.authKey, transcriptS, 'receiver', authR), true);

    // Cross-role replay must fail
    assert.equal(await verifyAuthMessage(receiverKeys.authKey, transcriptR, 'sender', authR), false);

    // Wrong secret or wrong resumeToken must fail verification
    const wrongKeys = await deriveHandshakeKeys({
      mode,
      sessionIdBytes,
      secretBytes: mode === MODE_INITIAL ? randomBytes(32) : secretBytes,
      resumeTokenBytes: mode === MODE_RESUME ? randomBytes(32) : null,
      localPrivateKey: receiverEph.privateKey,
      remotePublicKeyBytes: decodedS.publicKeyBytes,
      transcriptHash: transcriptR,
    });
    assert.equal(await verifyAuthMessage(wrongKeys.authKey, transcriptR, 'sender', authS), false);

    // Verify AEAD SessionCipher framing & tamper/replay/epoch protections
    const senderCipher = new SessionCipher({
      sessionKey: senderKeys.sessionKey,
      sessionIdBytes,
      localRole: 'sender',
      epoch: 0,
    });
    const receiverCipher = new SessionCipher({
      sessionKey: receiverKeys.sessionKey,
      sessionIdBytes,
      localRole: 'receiver',
      epoch: 0,
    });

    const msg0 = new TextEncoder().encode('hello-frame-0');
    const frame0 = await senderCipher.encrypt(msg0);
    assert.equal(frame0[0], 0x10);
    assert.equal(frame0[1], DIR_SENDER_TO_RECEIVER);
    const dec0 = await receiverCipher.decrypt(frame0);
    assert.deepEqual(dec0, msg0);
    assert.equal(receiverCipher.recvSeq, 1n);

    // Replay frame0 -> rejected
    await assert.rejects(() => receiverCipher.decrypt(frame0), /Out-of-order or replayed/);

    // Encrypt frame1 and test tampering, wrong epoch, wrong dir before decrypting genuine frame1
    const msg1 = new TextEncoder().encode('hello-frame-1');
    const frame1 = await senderCipher.encrypt(msg1);

    // Tampered ciphertext byte -> rejected, and recvSeq must NOT increment
    const tamperedCt = frame1.slice();
    tamperedCt[tamperedCt.length - 1] ^= 0x01;
    await assert.rejects(() => receiverCipher.decrypt(tamperedCt));
    assert.equal(receiverCipher.recvSeq, 1n);

    // Wrong epoch -> rejected
    const wrongEpoch = frame1.slice();
    wrongEpoch[4] = 1;
    await assert.rejects(() => receiverCipher.decrypt(wrongEpoch), /Unexpected frame epoch/);

    // Wrong direction -> rejected
    const wrongDir = frame1.slice();
    wrongDir[1] = DIR_RECEIVER_TO_SENDER;
    await assert.rejects(() => receiverCipher.decrypt(wrongDir), /Unexpected frame direction/);

    // Out-of-order seq (skip seq 1, send seq 2) -> rejected
    const msg2 = new TextEncoder().encode('hello-frame-2');
    const frame2 = await senderCipher.encrypt(msg2);
    await assert.rejects(() => receiverCipher.decrypt(frame2), /Out-of-order or replayed/);

    // Genuine frame1 then frame2 still decrypt cleanly
    assert.deepEqual(await receiverCipher.decrypt(frame1), msg1);
    assert.deepEqual(await receiverCipher.decrypt(frame2), msg2);

    // Receiver -> Sender direction
    const ackBytes = new TextEncoder().encode('receiver-ack');
    const ackFrame = await receiverCipher.encrypt(ackBytes);
    assert.equal(ackFrame[1], DIR_RECEIVER_TO_SENDER);
    assert.deepEqual(await senderCipher.decrypt(ackFrame), ackBytes);
  }
});

// ---------------------------------------------------------------------------
// 4. Manifest & Binary CHUNK Codec Validation
// ---------------------------------------------------------------------------
await runTest('4. validateManifest rejects path traversal & bad sizes; decodeChunkInner enforces exact lengths', async () => {
  const valid = validateManifest(
    {
      version: 1,
      shareName: 'Проект',
      totalSize: 100,
      isMultiFile: true,
      files: [
        { id: 0, relPath: 'Документы/README.md', size: 100 },
        { id: 1, relPath: 'empty.txt', size: 0 },
      ],
      resumeToken: 'a'.repeat(64),
    },
    MODE_INITIAL,
  );
  assert.equal(valid.files.length, 2);
  assert.equal(valid.resumeTokenBytes.byteLength, 32);

  // resumeToken rejected in resume mode
  assert.throws(
    () =>
      validateManifest(
        {
          version: 1,
          shareName: 'Проект',
          totalSize: 0,
          isMultiFile: false,
          files: [{ id: 0, relPath: 'empty.txt', size: 0 }],
          resumeToken: 'b'.repeat(64),
        },
        MODE_RESUME,
      ),
    /initial mode/,
  );

  // Path traversal, BiDi override, and trimmed dot segments rejected
  for (const badPath of [
    '../etc/passwd',
    '/etc/passwd',
    'dir/../secret',
    'dir/.. /secret',
    'dir/ . /secret',
    'a\\b.txt',
    'C:file.txt',
    'a//b',
    'invoice_\u202Efdp.exe',
    'report_\u2066hidden.txt',
  ]) {
    assert.throws(
      () =>
        validateManifest(
          {
            version: 1,
            shareName: 'bad',
            totalSize: 1,
            isMultiFile: false,
            files: [{ id: 0, relPath: badPath, size: 1 }],
          },
          MODE_INITIAL,
        ),
      `Expected path rejection for: ${JSON.stringify(badPath)}`,
    );
  }

  // Bad shareName: trimmed ".. ", ".", BiDi overrides
  for (const badShareName of ['.. ', ' ..', '.', ' . ', '   ', 'doc\u202Eexe', 'note\u2067.txt']) {
    assert.throws(
      () =>
        validateManifest(
          {
            version: 1,
            shareName: badShareName,
            totalSize: 1,
            isMultiFile: false,
            files: [{ id: 0, relPath: 'ok.txt', size: 1 }],
          },
          MODE_INITIAL,
        ),
      `Expected shareName rejection for: ${JSON.stringify(badShareName)}`,
    );
  }

  // isMultiFile: false with 2 files MUST be rejected
  assert.throws(
    () =>
      validateManifest(
        {
          version: 1,
          shareName: 'single.txt',
          totalSize: 2,
          isMultiFile: false,
          files: [
            { id: 0, relPath: 'a.txt', size: 1 },
            { id: 1, relPath: 'b.txt', size: 1 },
          ],
        },
        MODE_INITIAL,
      ),
    /must contain exactly 1 file/,
  );

  // totalSize mismatch rejected
  assert.throws(
    () =>
      validateManifest(
        {
          version: 1,
          shareName: 'bad',
          totalSize: 999,
          isMultiFile: false,
          files: [{ id: 0, relPath: 'a.bin', size: 10 }],
        },
        MODE_INITIAL,
      ),
    /totalSize mismatch/,
  );

  // Binary CHUNK encode/decode + length mismatch
  const payload = crypto.randomBytes(1234);
  const encoded = encodeChunkInner(7, 65536, payload);
  const decoded = decodeChunkInner(encoded);
  assert.equal(decoded.fileId, 7);
  assert.equal(decoded.offset, 65536);
  assert.equal(decoded.length, 1234);
  assert.deepEqual(Buffer.from(decoded.payload), payload);

  // Truncated CHUNK rejected
  assert.throws(() => decodeChunkInner(encoded.subarray(0, encoded.length - 1)), /CHUNK length mismatch/);
});

// ---------------------------------------------------------------------------
// 5. zip-stream.js: Standard & ZIP64 Verified via Python zipfile
// ---------------------------------------------------------------------------
await runTest('5. zip-stream.js streams multi-file UTF-8/Cyrillic & nested folders cleanly verified via Python zipfile', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'downdone-zip-test-'));
  try {
    const testFiles = [
      {
        relPath: 'Документы/Отчёт 2026.txt',
        data: Buffer.from('Привет, DownDone! Прямая P2P-передача работает.\n'.repeat(200), 'utf8'),
      },
      {
        relPath: 'Фото/Отпуск/снимок_01.bin',
        data: crypto.randomBytes(310 * 1024 + 17), // >310 KiB multi-chunk binary
      },
      {
        relPath: 'пустой_файл.txt',
        data: Buffer.alloc(0), // 0-byte file
      },
      {
        relPath: 'deep/nested/folder/data.json',
        data: Buffer.from(JSON.stringify({ ok: true, items: [1, 2, 3] }), 'utf8'),
      },
    ];

    for (const forceZip64 of [false, true]) {
      const zipPath = path.join(tmpDir, forceZip64 ? 'test-zip64.zip' : 'test-std.zip');
      const fd = fs.openSync(zipPath, 'w');
      try {
        const writer = new ZipStreamWriter(
          async (chunk) => {
            fs.writeSync(fd, chunk);
          },
          { forceZip64 },
        );

        for (const f of testFiles) {
          await writer.beginFile(f.relPath, { size: f.data.length });
          // Feed in 32 KiB chunks to exercise streaming
          for (let off = 0; off < f.data.length; off += 32768) {
            await writer.writeChunk(f.data.subarray(off, Math.min(off + 32768, f.data.length)));
          }
          await writer.endFile();
        }
        const summary = await writer.finalize();
        assert.equal(summary.fileCount, testFiles.length);
      } finally {
        fs.closeSync(fd);
      }

      // Verify extraction & SHA-256 of every single file using Python 3 zipfile
      const pyScript = `
import hashlib, json, sys, zipfile
zip_path = sys.argv[1]
out = {}
with zipfile.ZipFile(zip_path, 'r') as zf:
    bad = zf.testzip()
    if bad is not None:
        raise SystemExit(f"Corrupt ZIP entry: {bad}")
    for name in zf.namelist():
        data = zf.read(name)
        out[name] = {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
print(json.dumps(out, ensure_ascii=False))
`;
      const pyOut = execFileSync('python3', ['-c', pyScript, zipPath], { encoding: 'utf8' });
      const extracted = JSON.parse(pyOut);

      assert.equal(Object.keys(extracted).length, testFiles.length);
      for (const f of testFiles) {
        const expectedHash = crypto.createHash('sha256').update(f.data).digest('hex');
        assert.ok(extracted[f.relPath], `Missing extracted entry ${f.relPath} (zip64=${forceZip64})`);
        assert.equal(extracted[f.relPath].size, f.data.length);
        assert.equal(extracted[f.relPath].sha256, expectedHash);
      }
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------------------
// 6. Strict CSP Static HTML Audit (Zero inline <script>, <style>, style=)
// ---------------------------------------------------------------------------
await runTest('6. index.html, share.html, and gate.html contain zero inline scripts, zero <style>, zero style= attributes', async () => {
  for (const filename of ['index.html', 'share.html', 'gate.html']) {
    const html = fs.readFileSync(path.join(PUBLIC_DIR, filename), 'utf8');

    // No <style> tags
    assert.ok(!/<style\b/i.test(html), `${filename} must not contain <style> tags`);
    // No style="..." attributes
    assert.ok(!/\bstyle\s*=/i.test(html), `${filename} must not contain inline style= attributes`);
    // No inline event handlers (onclick=, onload=, etc.)
    assert.ok(!/\bon[a-z]+\s*=/i.test(html), `${filename} must not contain inline event handlers`);
    // Every <script> tag must have src="..." and empty body
    const scriptTags = [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)];
    for (const m of scriptTags) {
      assert.match(m[1], /\bsrc\s*=\s*"\/assets\/[^"]+"/, `${filename} <script> must load from /assets/`);
      assert.equal(m[2].trim(), '', `${filename} <script> must have empty body (zero inline JS)`);
    }
    // share.html & gate.html must stay noindex/nofollow; public landing index.html must be indexable with canonical URL
    if (filename === 'index.html') {
      assert.ok(!/<meta\s+name="robots"\s+content="[^"]*noindex/i.test(html), 'index.html must not block search indexing');
      assert.match(html, /<link\s+rel="canonical"\s+href="https:\/\/dd\.denbych\.com\/"/i);
    } else {
      assert.match(html, /<meta\s+name="robots"\s+content="noindex,\s*nofollow/i);
    }
    assert.match(html, /<meta\s+name="referrer"\s+content="no-referrer"/i);
    assert.match(html, /<meta\s+name="color-scheme"\s+content="dark(?: light)?"/i);
    assert.ok(html.includes('/assets/favicon.png'), `${filename} must reference /assets/favicon.png`);
    assert.ok(html.includes('/assets/logo.png'), `${filename} must reference /assets/logo.png`);
  }
});

// ---------------------------------------------------------------------------
// 7. STUN-Only iceServers Validation (Rejects turn:/turns:/credentials)
// ---------------------------------------------------------------------------
await runTest('7. parseIceServers & createSignalingServer accept stun: and strictly reject turn:/turns: URLs', async () => {
  assert.deepEqual(parseIceServers(undefined), []);
  assert.deepEqual(parseIceServers(''), []);
  assert.deepEqual(parseIceServers('stun:dd.denbych.com:3478, stun:stun.l.google.com:19302'), [
    { urls: 'stun:dd.denbych.com:3478' },
    { urls: 'stun:stun.l.google.com:19302' },
  ]);

  for (const bad of [
    'turn:dd.denbych.com:3478',
    'turns:dd.denbych.com:5349',
    ['stun:ok.example:3478', 'turn:bad.example:3478'],
    [{ urls: 'turn:relay.example:3478' }],
    [{ urls: 'stun:ok.example:3478', username: 'u', credential: 'p' }],
    'https://not-stun.example',
  ]) {
    assert.throws(() => parseIceServers(bad), `Expected parseIceServers to reject ${JSON.stringify(bad)}`);
    assert.throws(
      () => createSignalingServer({ iceServers: bad, sweepIntervalMs: 0, pingIntervalMs: 0 }),
      `Expected createSignalingServer to reject ${JSON.stringify(bad)}`,
    );
  }
});

// ---------------------------------------------------------------------------
// 8. HTTP Serving, Path Traversal Protection, & AUTH_OK iceServers Integration
// ---------------------------------------------------------------------------
await runTest('8. HTTP static serving (/, /s/:id, /assets/*), traversal 404, strict CSP, and AUTH_OK iceServers', async () => {
  const configuredIce = ['stun:dd.denbych.com:3478'];
  const app = createSignalingServer({
    iceServers: configuredIce,
    pingIntervalMs: 0,
    sweepIntervalMs: 0,
    logger: () => {},
  });

  await app.start(0, '127.0.0.1');
  const port = app.address().port;

  try {
    const expectedCsp =
      "default-src 'none'; script-src 'self'; worker-src 'self'; style-src 'self'; font-src 'self'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; frame-ancestors 'none'";

    // Landing page GET /
    const rootRes = await httpRequest(port, 'GET', '/');
    assert.equal(rootRes.status, 200);
    assert.equal(rootRes.headers['content-type'], 'text/html; charset=utf-8');
    assert.equal(rootRes.headers['content-security-policy'], expectedCsp);
    assert.equal(rootRes.headers['x-robots-tag'], 'noindex, nofollow, noarchive');
    assert.equal(rootRes.headers['x-content-type-options'], 'nosniff');
    assert.ok(rootRes.body.includes('https://github.com/nedkovsky/downdone/releases/latest/download/DownDone-macOS-arm64.dmg'));
    assert.ok(rootRes.body.includes('https://github.com/nedkovsky/downdone/releases/latest/download/DownDone-Windows-x64-setup.exe'));
    assert.ok(rootRes.body.includes('What about security and privacy?'));
    assert.ok(rootRes.body.includes('/assets/logo.png'));
    assert.ok(rootRes.body.includes('/assets/favicon.png'));

    // Create real session, verify GET /s/<valid> and GET /s/<missing> are byte-identical
    const createRes = await httpRequest(port, 'POST', '/api/v1/sessions');
    assert.equal(createRes.status, 201);
    const sess = JSON.parse(createRes.body);

    const shareValid = await httpRequest(port, 'GET', `/s/${sess.sessionId}`);
    const shareMissing = await httpRequest(port, 'GET', '/s/nonexistent-session-id-999');
    assert.equal(shareValid.status, 200);
    assert.equal(shareMissing.status, 200);
    assert.equal(shareValid.body, shareMissing.body, 'GET /s/:id must be byte-identical for valid and missing IDs');
    assert.equal(shareValid.headers['content-security-policy'], expectedCsp);
    assert.equal(shareValid.headers['x-robots-tag'], 'noindex, nofollow, noarchive');
    assert.equal(shareValid.headers['referrer-policy'], 'no-referrer');
    assert.equal(shareValid.headers['x-content-type-options'], 'nosniff');
    assert.ok(!shareValid.body.includes(sess.sessionId));
    assert.ok(shareValid.body.includes('/assets/logo.png'));
    assert.ok(shareValid.body.includes('/assets/favicon.png'));

    // All allowlisted assets return 200 with exact Content-Type & security headers
    const assetChecks = [
      ['share.css', 'text/css; charset=utf-8'],
      ['landing.css', 'text/css; charset=utf-8'],
      ['gate.css', 'text/css; charset=utf-8'],
      ['gate.js', 'application/javascript; charset=utf-8'],
      ['site-theme.css', 'text/css; charset=utf-8'],
      ['site-theme.js', 'application/javascript; charset=utf-8'],
      ['site-share.js', 'application/javascript; charset=utf-8'],
      ['site-icons.svg', 'image/svg+xml'],
      ['share-app.js', 'application/javascript; charset=utf-8'],
      ['share-crypto.js', 'application/javascript; charset=utf-8'],
      ['sha256-stream.js', 'application/javascript; charset=utf-8'],
      ['zip-stream.js', 'application/javascript; charset=utf-8'],
      ['opfs-worker.js', 'application/javascript; charset=utf-8'],
      ['logo.png', 'image/png'],
      ['favicon.png', 'image/png'],
    ];
    for (const [name, expectedType] of assetChecks) {
      const r = await httpRequest(port, 'GET', `/assets/${name}`);
      assert.equal(r.status, 200, `Expected 200 for /assets/${name}`);
      assert.equal(r.headers['content-type'], expectedType);
      assert.equal(r.headers['x-content-type-options'], 'nosniff');
      assert.equal(r.headers['x-robots-tag'], 'noindex, nofollow, noarchive');
      assert.equal(r.headers['content-security-policy'], expectedCsp);
      if (expectedType === 'image/png') {
        assert.ok(
          r.raw.length >= 8 && r.raw.subarray(0, 4).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47])),
          `/assets/${name} must start with PNG magic bytes (89 50 4e 47)`,
        );
      }
    }

    // Path traversal & unknown asset attempts MUST return 404
    for (const badPath of [
      '/assets/../src/server.mjs',
      '/assets/%2e%2e/src/server.mjs',
      '/assets/..%2fsrc/server.mjs',
      '/assets/share.html',
      '/assets/nonexistent.js',
      '/assets/',
    ]) {
      const r = await httpRequest(port, 'GET', badPath);
      assert.equal(r.status, 404, `Expected 404 for ${badPath}, got ${r.status}`);
    }

    // AUTH_OK includes configured STUN-only iceServers, peerId, senderOnline
    const senderWs = await MiniWs.connect(port);
    const sCh = await senderWs.nextJson();
    senderWs.sendJson({
      type: 'AUTH_SENDER',
      sessionId: sess.sessionId,
      proof: computeHmacHex(sha256Buffer(sess.senderToken), sCh.nonce),
    });
    const senderOk = await senderWs.nextJson();
    assert.equal(senderOk.type, 'AUTH_OK');
    assert.deepEqual(senderOk.iceServers, [{ urls: 'stun:dd.denbych.com:3478' }]);

    const recvWs = await MiniWs.connect(port);
    await recvWs.nextJson(); // CHALLENGE
    recvWs.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });
    const recvOk = await recvWs.nextJson();
    assert.equal(recvOk.type, 'AUTH_OK');
    assert.equal(recvOk.role, 'receiver');
    assert.equal(recvOk.senderOnline, true);
    assert.match(recvOk.peerId, /^[0-9a-f]{32}$/);
    assert.deepEqual(recvOk.iceServers, [{ urls: 'stun:dd.denbych.com:3478' }]);

    recvWs.close();
    senderWs.close();
  } finally {
    await app.stop();
  }
});

// ---------------------------------------------------------------------------
// 9. Regression: Concurrent SessionCipher.encrypt() Never Reuses Nonces
// ---------------------------------------------------------------------------
await runTest('9. Concurrent Promise.all(cipher.encrypt) emits strictly monotonic distinct nonces (seq 0, 1, 2...)', async () => {
  const sessionIdBytes = randomBytes(16);
  const rawKey = randomBytes(32);
  const aesKey = await globalThis.crypto.subtle.importKey(
    'raw',
    rawKey,
    { name: 'AES-GCM', length: 256 },
    false,
    ['encrypt', 'decrypt'],
  );

  const tx = new SessionCipher({ sessionKey: aesKey, sessionIdBytes, localRole: 'receiver', epoch: 0 });
  const rx = new SessionCipher({ sessionKey: aesKey, sessionIdBytes, localRole: 'sender', epoch: 0 });

  const payloads = Array.from({ length: 8 }, (_, i) => new TextEncoder().encode(`concurrent-msg-${i}`));
  const frames = await Promise.all(payloads.map((p) => tx.encrypt(p)));

  const seenNonces = new Set();
  for (let i = 0; i < frames.length; i += 1) {
    const f = frames[i];
    const view = new DataView(f.buffer, f.byteOffset, f.byteLength);
    const seq = view.getBigUint64(5, false);
    assert.equal(seq, BigInt(i), `Expected seq=${i}, got ${seq}`);
    const nonceHex = Buffer.from(f.subarray(1, 13)).toString('hex');
    assert.ok(!seenNonces.has(nonceHex), `Duplicate AES-GCM nonce detected: ${nonceHex}`);
    seenNonces.add(nonceHex);

    const decrypted = await rx.decrypt(f);
    assert.deepEqual(decrypted, payloads[i]);
  }
  assert.equal(tx.sendSeq, 8n);
  assert.equal(rx.recvSeq, 8n);
});

// ---------------------------------------------------------------------------
// 10. Custom PIN Gate (/_auth, /gate/page, /gate/api/login, /gate/api/logout)
// ---------------------------------------------------------------------------
await runTest('10. Custom PIN Gate enforces auth cookie, rate limit (429 after 5 attempts), logout, and zero PIN logging', async () => {
  const testPin = '7391';
  const wrongPin = '0000';
  const pinSha256 = crypto.createHash('sha256').update(testPin, 'utf8').digest('hex');
  const cookieSecret = crypto.randomBytes(32).toString('hex');
  const capturedLogs = [];
  let fakeNow = Date.now();

  const app = createSignalingServer({
    gatePinSha256: pinSha256,
    gateCookieSecret: cookieSecret,
    gateCookieSecure: true,
    now: () => fakeNow,
    pingIntervalMs: 0,
    sweepIntervalMs: 0,
    logger: (line) => capturedLogs.push(line),
  });

  await app.start(0, '127.0.0.1');
  const port = app.address().port;

  try {
    const expectedCsp =
      "default-src 'none'; script-src 'self'; worker-src 'self'; style-src 'self'; font-src 'self'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; frame-ancestors 'none'";

    // GET /gate/page serves strict CSP + noindex + no-referrer HTML
    const pageRes = await httpRequest(port, 'GET', '/gate/page');
    assert.equal(pageRes.status, 200);
    assert.equal(pageRes.headers['content-type'], 'text/html; charset=utf-8');
    assert.equal(pageRes.headers['x-robots-tag'], 'noindex, nofollow, noarchive');
    assert.equal(pageRes.headers['referrer-policy'], 'no-referrer');
    assert.equal(pageRes.headers['x-content-type-options'], 'nosniff');
    assert.equal(pageRes.headers['content-security-policy'], expectedCsp);
    assert.ok(pageRes.body.includes('DownDone'));
    assert.ok(pageRes.body.includes('/assets/logo.png'));
    assert.ok(pageRes.body.includes('/assets/favicon.png'));

    // GET /_auth without cookie -> 401
    const authMissing = await httpRequest(port, 'GET', '/_auth');
    assert.equal(authMissing.status, 401);

    // POST /gate/api/login with wrong PIN -> 401 INVALID_PIN
    const wrongRes = await httpRequest(port, 'POST', '/gate/api/login', {
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ pin: wrongPin }),
    });
    assert.equal(wrongRes.status, 401);
    assert.deepEqual(JSON.parse(wrongRes.body), { error: 'INVALID_PIN' });
    assert.equal(wrongRes.headers['set-cookie'], undefined);

    // POST /gate/api/login with right PIN -> 200 + __Host-dd_gate cookie
    const okRes = await httpRequest(port, 'POST', '/gate/api/login', {
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ pin: testPin }),
    });
    assert.equal(okRes.status, 200);
    assert.deepEqual(JSON.parse(okRes.body), { ok: true });
    const setCookieHeader = Array.isArray(okRes.headers['set-cookie'])
      ? okRes.headers['set-cookie'][0]
      : okRes.headers['set-cookie'];
    assert.ok(typeof setCookieHeader === 'string' && setCookieHeader.startsWith('__Host-dd_gate='));
    assert.ok(setCookieHeader.includes('Path=/'));
    assert.ok(setCookieHeader.includes('Secure'));
    assert.ok(setCookieHeader.includes('HttpOnly'));
    assert.ok(setCookieHeader.includes('SameSite=Lax'));
    assert.ok(setCookieHeader.includes('Max-Age=2592000'));

    const cookiePair = setCookieHeader.split(';')[0];
    const cookieValue = cookiePair.slice('__Host-dd_gate='.length);

    // GET /_auth with valid cookie -> 204
    const authOk = await httpRequest(port, 'GET', '/_auth', {
      headers: { Cookie: cookiePair },
    });
    assert.equal(authOk.status, 204);

    // GET /_auth with tampered cookie -> 401
    const lastChar = cookieValue.slice(-1);
    const flippedChar = lastChar === '0' ? '1' : '0';
    const tamperedCookie = `__Host-dd_gate=${cookieValue.slice(0, -1)}${flippedChar}`;
    const authTampered = await httpRequest(port, 'GET', '/_auth', {
      headers: { Cookie: tamperedCookie },
    });
    assert.equal(authTampered.status, 401);

    // GET /_auth with expired cookie -> 401
    const savedNow = fakeNow;
    fakeNow += 31 * 24 * 60 * 60 * 1000;
    const authExpired = await httpRequest(port, 'GET', '/_auth', {
      headers: { Cookie: cookiePair },
    });
    assert.equal(authExpired.status, 401);
    fakeNow = savedNow;

    // POST /gate/api/logout clears cookie with Max-Age=0
    const logoutRes = await httpRequest(port, 'POST', '/gate/api/logout');
    assert.equal(logoutRes.status, 200);
    assert.deepEqual(JSON.parse(logoutRes.body), { ok: true });
    const clearCookie = Array.isArray(logoutRes.headers['set-cookie'])
      ? logoutRes.headers['set-cookie'][0]
      : logoutRes.headers['set-cookie'];
    assert.ok(typeof clearCookie === 'string' && clearCookie.startsWith('__Host-dd_gate=;'));
    assert.ok(clearCookie.includes('Max-Age=0'));

    // Rate limit: 2 login attempts already used above; 3 more reach 5/15m, 6th returns 429 + Retry-After
    for (let i = 0; i < 3; i += 1) {
      const r = await httpRequest(port, 'POST', '/gate/api/login', {
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ pin: wrongPin }),
      });
      assert.equal(r.status, 401, `Attempt ${i + 3} should still be 401`);
    }
    const limitedRes = await httpRequest(port, 'POST', '/gate/api/login', {
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ pin: testPin }),
    });
    assert.equal(limitedRes.status, 429);
    assert.deepEqual(JSON.parse(limitedRes.body), { error: 'RATE_LIMITED' });
    assert.ok(Number(limitedRes.headers['retry-after']) >= 1);

    // Verify PIN and cookie token NEVER appear in captured server logs
    const allLogs = capturedLogs.join('\n');
    assert.ok(!allLogs.includes(testPin), 'Server logs must NEVER contain the PIN');
    assert.ok(!allLogs.includes(wrongPin), 'Server logs must NEVER contain attempted PINs');
    assert.ok(!allLogs.includes(cookieValue), 'Server logs must NEVER contain gate cookie tokens');
    assert.ok(!allLogs.includes(cookieSecret), 'Server logs must NEVER contain gateCookieSecret');
  } finally {
    await app.stop();
  }
});

console.log(`\nStage 11D Verification Summary: ${passed} passed, ${failed} failed`);
if (failed > 0) {
  process.exit(1);
}
