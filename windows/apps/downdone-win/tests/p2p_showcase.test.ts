import assert from 'node:assert/strict';
import test from 'node:test';
import { registerHooks } from 'node:module';
import { existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import * as refCrypto from '../../../../Server/signaling/public/assets/share-crypto.js';
import * as tsCrypto from '../src/p2p/crypto.ts';

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (
      (specifier.startsWith('./') || specifier.startsWith('../')) &&
      !/\.[a-zA-Z0-9]+$/.test(specifier) &&
      context.parentURL?.startsWith('file://')
    ) {
      const candidate = new URL(`${specifier}.ts`, context.parentURL);
      if (existsSync(fileURLToPath(candidate))) {
        return nextResolve(candidate.href, context);
      }
    }
    return nextResolve(specifier, context);
  },
});

const { P2pSenderSession } = await import('../src/p2p/session.ts');
type P2pSessionSnapshot = import('../src/p2p/session.ts').P2pSessionSnapshot;
import {
  INNER_CHUNK,
  INNER_FILE_COMPLETE,
  INNER_MANIFEST,
  INNER_RANGE_ACK,
  INNER_REQUEST_RANGE,
  INNER_REQUEST_THUMBNAIL,
  INNER_SELECT_ACK,
  INNER_SELECT_FILES,
  INNER_THUMBNAIL_DATA,
  INNER_TRANSFER_COMPLETE_ACK,
  MODE_INITIAL,
  MODE_RESUME,
  MSG_HELLO_RECEIVER,
  MSG_HELLO_SENDER,
  SessionCipher,
  base64UrlDecode,
  bytesToHex,
  computeAuthMessage,
  computeTranscriptHash,
  decodeChunkInner,
  decodeHello,
  decodeJsonInner,
  decodeThumbnailDataInner,
  deriveHandshakeKeys,
  encodeHello,
  encodeJsonInner,
  encodeThumbnailDataInner,
  generateEphemeralKeyPair,
  randomBytes,
  validateManifest,
  verifyAuthMessage,
} from '../src/p2p/crypto.ts';
import { createHash } from 'node:crypto';

function sha256Hex(buf: Uint8Array): string {
  return createHash('sha256').update(buf).digest('hex');
}

test('Stage 3 thumbnail codec parity, bounds enforcement, and manifest capability flags', async () => {
  const thumbData = randomBytes(1200);
  const tsEncoded = tsCrypto.encodeThumbnailDataInner({
    fileId: 12,
    ok: true,
    mimeType: 'image/jpeg',
    data: thumbData,
  });
  const refDecoded = refCrypto.decodeThumbnailDataInner(tsEncoded);
  assert.equal(refDecoded.fileId, 12);
  assert.equal(refDecoded.ok, true);
  assert.equal(refDecoded.mimeType, 'image/jpeg');
  assert.deepEqual(Buffer.from(refDecoded.data), Buffer.from(thumbData));

  const refUnavailable = refCrypto.encodeThumbnailDataInner({ fileId: 9, ok: false });
  const tsDecodedUnavail = decodeThumbnailDataInner(refUnavailable);
  assert.equal(tsDecodedUnavail.fileId, 9);
  assert.equal(tsDecodedUnavail.ok, false);

  assert.throws(
    () =>
      encodeThumbnailDataInner({
        fileId: 1,
        ok: true,
        mimeType: 'image/jpeg',
        data: new Uint8Array(tsCrypto.MAX_THUMBNAIL_BYTES + 1),
      }),
    /out of bounds/,
  );

  // Backward compatibility: legacy manifest without supportsSelection / supportsThumbnails
  const legacy = validateManifest(
    {
      version: 1,
      shareName: 'Legacy',
      totalSize: 10,
      isMultiFile: false,
      files: [{ id: 0, relPath: 'file.bin', size: 10 }],
    },
    MODE_INITIAL,
  );
  assert.equal(legacy.supportsSelection, false);
  assert.equal(legacy.supportsThumbnails, false);
  assert.equal(legacy.files[0].hasThumb, false);
});

class FakeDataChannel {
  readyState = 'open';
  bufferedAmount = 0;
  bufferedAmountLowThreshold = 0;
  binaryType = 'arraybuffer';
  onopen: (() => void) | null = null;
  onmessage: ((ev: { data: ArrayBuffer }) => void) | null = null;
  onclose: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onbufferedamountlow: (() => void) | null = null;
  sent: Uint8Array[] = [];
  onSent: ((frame: Uint8Array) => void) | null = null;

  send(data: Uint8Array): void {
    const copy = new Uint8Array(data);
    this.sent.push(copy);
    this.onSent?.(copy);
  }
  close(): void {
    this.readyState = 'closed';
  }
}

async function setupSenderHarness(fileCount = 100) {
  const files: Array<{ id: number; relativePath: string; data: Uint8Array }> = [];
  for (let i = 0; i < fileCount; i += 1) {
    const rel =
      i === 0
        ? 'Фото/снимок.jpg'
        : i === 3
          ? 'Документы/Отчёт 🚀/данные.txt'
          : i === 47
            ? 'Папка А/общий.bin'
            : i === 98
              ? 'Папка Б/общий.bin'
              : `Вложенная_${i % 5}/файл_${i}.dat`;
    const data = new Uint8Array(512 + i * 13);
    data.fill((i + 1) & 0xff);
    files.push({ id: i, relativePath: rel, data });
  }

  const readCalls: number[] = [];
  let claimCalls = 0;
  let completeCalls = 0;

  const mockApi = {
    p2pPrepareSend: async () => ({
      sendId: 'send-test-1',
      manifest: {
        rootName: 'Тестовая папка',
        isDirectory: true,
        totalBytes: files.reduce((s, f) => s + f.data.byteLength, 0),
        files: files.map((f) => ({ id: f.id, relativePath: f.relativePath, sizeBytes: f.data.byteLength })),
      },
    }),
    p2pReadChunk: async (_sendId: string, fileId: number, offset: number, length: number) => {
      readCalls.push(fileId);
      const slice = files[fileId].data.subarray(offset, offset + length);
      return Buffer.from(slice).toString('base64');
    },
    p2pReadImageForThumbnail: async () => null,
    p2pFileSha256: async (_sendId: string, fileId: number) => sha256Hex(files[fileId].data),
    p2pVerifySenderTailHash: async (_sendId: string, fileId: number, offset: number, expectedHex: string) => {
      const start = Math.max(0, offset - 65_536);
      const actual = sha256Hex(files[fileId].data.subarray(start, offset));
      return actual === expectedHex.toLowerCase();
    },
    p2pCloseSend: async () => {},
  };

  const snapshots: P2pSessionSnapshot[] = [];
  const session = new P2pSenderSession((snap) => snapshots.push(snap), 'https://dd.denbych.com', {
    api: mockApi as unknown as typeof import('../src/api/tauri.ts').api,
  });

  // Initialize internal manifest & session keys
  const sAny = session as unknown as Record<string, unknown>;
  const prepared = await mockApi.p2pPrepareSend();
  sAny.sendId = prepared.sendId;
  sAny.manifest = prepared.manifest;
  const sidBytes = randomBytes(16);
  const secretBytes = randomBytes(32);
  const resumeTokenBytes = randomBytes(32);
  sAny.sessionId = 'test-sid';
  sAny.sessionIdBytes = sidBytes;
  sAny.secretBytes = secretBytes;
  sAny.resumeTokenBytes = resumeTokenBytes;
  sAny.activePeerId = 'peer-1';
  sAny.claimed = false;
  sAny.signaling = {
    claim: async () => {
      claimCalls += 1;
    },
    sendTransferStarted: () => {},
    sendComplete: () => {
      completeCalls += 1;
    },
    sendAuthRejected: () => {},
    sendBye: () => {},
    close: () => {},
  };

  async function connectReceiver(mode: number) {
    const dc = new FakeDataChannel();
    const fpS =
      'sha-256 aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99';
    const fpR =
      'sha-256 11:22:33:44:55:66:77:88:99:00:aa:bb:cc:dd:ee:ff:11:22:33:44:55:66:77:88:99:00:aa:bb:cc:dd:ee:ff';

    sAny.currentMode = mode;
    sAny.dc = dc;
    sAny.localFp = fpS;
    sAny.remoteFp = fpR;
    sAny.phase = 'wait_hello';
    sAny.snapshot = { ...session.getSnapshot(), status: 'handshaking' };

    const outFrames: Uint8Array[] = [];
    const waiters: Array<(frame: Uint8Array) => void> = [];
    dc.onSent = (frame) => {
      const w = waiters.shift();
      if (w) w(frame);
      else outFrames.push(frame);
    };
    const nextFrame = () =>
      outFrames.length > 0
        ? Promise.resolve(outFrames.shift()!)
        : new Promise<Uint8Array>((res) => waiters.push(res));

    await (sAny.onDataChannelOpen as () => Promise<void>)();
    const helloS = decodeHello(await nextFrame(), MSG_HELLO_SENDER);

    const rKP = await generateEphemeralKeyPair();
    const nonceR = randomBytes(32);
    const helloR = encodeHello({
      type: MSG_HELLO_RECEIVER,
      mode,
      publicKeyBytes: rKP.publicKeyBytes,
      nonce: nonceR,
    });
    await (sAny.handleDataChannelMessage as (d: ArrayBuffer) => Promise<void>)(helloR.buffer);

    const tHash = await computeTranscriptHash({
      sessionIdBytes: sidBytes,
      mode,
      fpSender: fpS,
      fpReceiver: fpR,
      pubSender: helloS.publicKeyBytes,
      pubReceiver: rKP.publicKeyBytes,
      nonceSender: helloS.nonce,
      nonceReceiver: nonceR,
    });
    const rDerived = await deriveHandshakeKeys({
      mode,
      sessionIdBytes: sidBytes,
      secretBytes,
      resumeTokenBytes: mode === MODE_RESUME ? resumeTokenBytes : null,
      localPrivateKey: rKP.privateKey,
      remotePublicKeyBytes: helloS.publicKeyBytes,
      transcriptHash: tHash,
    });
    const receiverCipher = new SessionCipher({
      sessionKey: rDerived.sessionKey,
      sessionIdBytes: sidBytes,
      localRole: 'receiver',
    });

    const authR = await computeAuthMessage(rDerived.authKey, tHash, 'receiver');
    await (sAny.handleDataChannelMessage as (d: ArrayBuffer) => Promise<void>)(authR.buffer);
    const authS = await nextFrame();
    assert.equal(await verifyAuthMessage(rDerived.authKey, tHash, 'sender', authS), true);

    const manifestPt = await receiverCipher.decrypt(await nextFrame());
    const manifest = validateManifest(decodeJsonInner(manifestPt, INNER_MANIFEST), mode);

    const sendToSender = async (inner: Uint8Array) => {
      const frame = await receiverCipher.encrypt(inner);
      await (sAny.handleDataChannelMessage as (d: ArrayBuffer) => Promise<void>)(frame.buffer);
    };
    const recvFromSender = async () => receiverCipher.decrypt(await nextFrame());

    return { manifest, sendToSender, recvFromSender };
  }

  return {
    files,
    session,
    connectReceiver,
    getReadCalls: () => readCalls.slice(),
    getClaimCalls: () => claimCalls,
    getCompleteCalls: () => completeCalls,
    snapshots,
  };
}

test('Windows P2pSenderSession: 100-file selective transfer (3 files), thumbnail without claim, unselected rejection, and resume', async () => {
  const h = await setupSenderHarness(100);
  const conn1 = await h.connectReceiver(MODE_INITIAL);
  assert.equal(conn1.manifest.supportsSelection, true);
  assert.equal(conn1.manifest.supportsThumbnails, true);
  assert.equal(conn1.manifest.files[0].hasThumb, true);
  assert.equal(conn1.manifest.files[3].hasThumb, false);

  // Thumbnail request MUST NOT claim the one-time link
  await conn1.sendToSender(encodeJsonInner(INNER_REQUEST_THUMBNAIL, { fileId: 3, maxSide: 240 }));
  const thumbRes = decodeThumbnailDataInner(await conn1.recvFromSender());
  assert.equal(thumbRes.fileId, 3);
  assert.equal(thumbRes.ok, false);
  assert.equal(h.getClaimCalls(), 0);

  // Select 3 files (3, 47, 98)
  const selectedIds = [3, 47, 98];
  const expectedTotal = selectedIds.reduce((s, id) => s + h.files[id].data.byteLength, 0);
  await conn1.sendToSender(encodeJsonInner(INNER_SELECT_FILES, { fileIds: selectedIds }));
  const selAck = decodeJsonInner(await conn1.recvFromSender(), INNER_SELECT_ACK);
  assert.equal(selAck.ok, true);
  assert.equal(selAck.selectedCount, 3);
  assert.equal(selAck.totalSize, expectedTotal);
  assert.equal(h.session.getSnapshot().fileCount, 3);
  assert.equal(h.session.getSnapshot().totalBytes, expectedTotal);

  // Unselected file MUST be rejected (without claiming one-time link)
  await conn1.sendToSender(
    encodeJsonInner(INNER_REQUEST_RANGE, { fileId: 10, offset: 0, creditBytes: 1024 * 1024 }),
  );
  const rejAck = decodeJsonInner(await conn1.recvFromSender(), INNER_RANGE_ACK);
  assert.equal(rejAck.ok, false);
  assert.equal(h.getClaimCalls(), 0);

  // Transfer first selected file (id 3) -> claims link
  await conn1.sendToSender(
    encodeJsonInner(INNER_REQUEST_RANGE, { fileId: 3, offset: 0, creditBytes: 1024 * 1024 }),
  );
  const rAck3 = decodeJsonInner(await conn1.recvFromSender(), INNER_RANGE_ACK);
  assert.equal(rAck3.ok, true);
  assert.equal(h.getClaimCalls(), 1);
  const chunk3 = decodeChunkInner(await conn1.recvFromSender());
  assert.deepEqual(Buffer.from(chunk3.payload), Buffer.from(h.files[3].data));
  const comp3 = decodeJsonInner(await conn1.recvFromSender(), INNER_FILE_COMPLETE);
  assert.equal(comp3.sha256, sha256Hex(h.files[3].data));

  // Simulate disconnect and MODE_RESUME
  const conn2 = await h.connectReceiver(MODE_RESUME);
  await conn2.sendToSender(encodeJsonInner(INNER_SELECT_FILES, { fileIds: selectedIds }));
  const selAck2 = decodeJsonInner(await conn2.recvFromSender(), INNER_SELECT_ACK);
  assert.equal(selAck2.ok, true);

  // Changing selection on resume MUST be rejected
  await conn2.sendToSender(encodeJsonInner(INNER_SELECT_FILES, { fileIds: [3, 47] }));
  const selRej = decodeJsonInner(await conn2.recvFromSender(), INNER_SELECT_ACK);
  assert.equal(selRej.ok, false);

  // Resume remaining two files (47 from mid-offset, 98 from 0)
  const midOff = 256;
  const tail47 = sha256Hex(h.files[47].data.subarray(0, midOff));
  await conn2.sendToSender(
    encodeJsonInner(INNER_REQUEST_RANGE, {
      fileId: 47,
      offset: midOff,
      creditBytes: 1024 * 1024,
      tailHash: tail47,
    }),
  );
  const rAck47 = decodeJsonInner(await conn2.recvFromSender(), INNER_RANGE_ACK);
  assert.equal(rAck47.ok, true);
  assert.equal(rAck47.acceptedOffset, midOff);
  const chunk47 = decodeChunkInner(await conn2.recvFromSender());
  assert.deepEqual(Buffer.from(chunk47.payload), Buffer.from(h.files[47].data.subarray(midOff)));
  const comp47 = decodeJsonInner(await conn2.recvFromSender(), INNER_FILE_COMPLETE);

  await conn2.sendToSender(
    encodeJsonInner(INNER_REQUEST_RANGE, { fileId: 98, offset: 0, creditBytes: 1024 * 1024 }),
  );
  decodeJsonInner(await conn2.recvFromSender(), INNER_RANGE_ACK);
  decodeChunkInner(await conn2.recvFromSender());
  const comp98 = decodeJsonInner(await conn2.recvFromSender(), INNER_FILE_COMPLETE);

  await conn2.sendToSender(
    encodeJsonInner(INNER_TRANSFER_COMPLETE_ACK, {
      mode: 'opfs_verified',
      verifiedFiles: [
        { fileId: 3, size: h.files[3].data.byteLength, sha256: comp3.sha256 as string },
        { fileId: 47, size: h.files[47].data.byteLength, sha256: comp47.sha256 as string },
        { fileId: 98, size: h.files[98].data.byteLength, sha256: comp98.sha256 as string },
      ],
    }),
  );

  assert.equal(h.getCompleteCalls(), 1);
  assert.equal(h.session.getSnapshot().status, 'completed');
  assert.deepEqual(Array.from(new Set(h.getReadCalls())).sort((a, b) => a - b), [3, 47, 98]);
});

test('Windows P2pSenderSession: old receiver backward compatibility (no SELECT_FILES)', async () => {
  const h = await setupSenderHarness(3);
  const conn = await h.connectReceiver(MODE_INITIAL);
  const verifiedFiles: Array<{ fileId: number; size: number; sha256: string }> = [];

  for (const f of h.files) {
    await conn.sendToSender(
      encodeJsonInner(INNER_REQUEST_RANGE, { fileId: f.id, offset: 0, creditBytes: 1024 * 1024 }),
    );
    decodeJsonInner(await conn.recvFromSender(), INNER_RANGE_ACK);
    decodeChunkInner(await conn.recvFromSender());
    const comp = decodeJsonInner(await conn.recvFromSender(), INNER_FILE_COMPLETE);
    verifiedFiles.push({ fileId: f.id, size: f.data.byteLength, sha256: comp.sha256 as string });
  }

  await conn.sendToSender(
    encodeJsonInner(INNER_TRANSFER_COMPLETE_ACK, { mode: 'disk_saved', verifiedFiles }),
  );
  assert.equal(h.getCompleteCalls(), 1);
  assert.equal(h.session.getSnapshot().status, 'completed');
});

test('Stage 8.4: non-sequential selection is order-independent and duplicate/unknown ids are rejected', async () => {
  const h = await setupSenderHarness(100);
  const conn = await h.connectReceiver(MODE_INITIAL);

  // Duplicate card must not silently collapse into a smaller set.
  await conn.sendToSender(encodeJsonInner(INNER_SELECT_FILES, { fileIds: [3, 3, 98] }));
  const dupAck = decodeJsonInner(await conn.recvFromSender(), INNER_SELECT_ACK);
  assert.equal(dupAck.ok, false);
  assert.match(String(dupAck.reason), /duplicate/i);
  assert.equal(dupAck.selectedCount, 0);

  // An id that is not in the manifest must not be ignored.
  await conn.sendToSender(encodeJsonInner(INNER_SELECT_FILES, { fileIds: [3, 999] }));
  const unknownAck = decodeJsonInner(await conn.recvFromSender(), INNER_SELECT_ACK);
  assert.equal(unknownAck.ok, false);
  assert.match(String(unknownAck.reason), /unknown/i);

  // The same three cards in reverse click order are one and the same set.
  const selectedIds = [98, 3, 47];
  const expectedTotal = selectedIds.reduce((s, id) => s + h.files[id].data.byteLength, 0);
  await conn.sendToSender(encodeJsonInner(INNER_SELECT_FILES, { fileIds: selectedIds }));
  const ack = decodeJsonInner(await conn.recvFromSender(), INNER_SELECT_ACK);
  assert.equal(ack.ok, true);
  assert.equal(ack.selectedCount, 3);
  assert.equal(ack.totalSize, expectedTotal);
  assert.equal(h.session.getSnapshot().fileCount, 3);
  assert.equal(h.session.getSnapshot().totalBytes, expectedTotal);
});

test('Stage 8.4: replayed REQUEST_RANGE after FILE_COMPLETE must not send the file twice', async () => {
  const h = await setupSenderHarness(100);
  const conn = await h.connectReceiver(MODE_INITIAL);
  await conn.sendToSender(encodeJsonInner(INNER_SELECT_FILES, { fileIds: [3] }));
  decodeJsonInner(await conn.recvFromSender(), INNER_SELECT_ACK);

  const request = encodeJsonInner(INNER_REQUEST_RANGE, {
    fileId: 3,
    offset: 0,
    creditBytes: 1024 * 1024,
  });
  await conn.sendToSender(request);
  const firstAck = decodeJsonInner(await conn.recvFromSender(), INNER_RANGE_ACK);
  assert.equal(firstAck.ok, true);
  decodeChunkInner(await conn.recvFromSender());
  decodeJsonInner(await conn.recvFromSender(), INNER_FILE_COMPLETE);
  const readsAfterFirst = h.getReadCalls().filter((id) => id === 3).length;
  assert.equal(readsAfterFirst, 1);

  // The same channel can replay the exact same request. It must be
  // idempotent: no second ACK with ok:true and no second file body on the wire.
  await conn.sendToSender(request);
  const secondAck = decodeJsonInner(await conn.recvFromSender(), INNER_RANGE_ACK);
  assert.equal(h.getReadCalls().filter((id) => id === 3).length, readsAfterFirst);
  assert.equal(secondAck.ok, false);
  assert.equal(h.getCompleteCalls(), 0);
  assert.equal(h.session.getSnapshot().status, 'transferring');

  // A disconnected receiver may not have persisted the last chunk. Reauthenticate
  // and allow a verified tail on a fresh channel even after FILE_COMPLETE.
  const resumed = await h.connectReceiver(MODE_RESUME);
  await resumed.sendToSender(encodeJsonInner(INNER_SELECT_FILES, { fileIds: [3] }));
  assert.equal(decodeJsonInner(await resumed.recvFromSender(), INNER_SELECT_ACK).ok, true);
  const data = h.files[3].data;
  const offset = 128;
  await resumed.sendToSender(encodeJsonInner(INNER_REQUEST_RANGE, {
    fileId: 3, offset, creditBytes: 1024 * 1024, tailHash: sha256Hex(data.subarray(0, offset)),
  }));
  const ack = decodeJsonInner(await resumed.recvFromSender(), INNER_RANGE_ACK);
  assert.equal(ack.ok, true);
  assert.equal(ack.acceptedOffset, offset);
  const chunk = decodeChunkInner(await resumed.recvFromSender());
  assert.deepEqual(Buffer.from(chunk.payload), Buffer.from(data.subarray(offset)));
  const completed = decodeJsonInner(await resumed.recvFromSender(), INNER_FILE_COMPLETE);
  assert.equal(completed.sha256, sha256Hex(data));
  await resumed.sendToSender(request);
  assert.equal(decodeJsonInner(await resumed.recvFromSender(), INNER_RANGE_ACK).ok, false);
  assert.equal(h.getReadCalls().filter((id) => id === 3).length, 2);
  await resumed.sendToSender(encodeJsonInner(INNER_TRANSFER_COMPLETE_ACK, {
    mode: 'disk_saved',
    verifiedFiles: [{ fileId: 3, size: data.byteLength, sha256: sha256Hex(data) }],
  }));
  assert.equal(h.getCompleteCalls(), 1);
  assert.equal(h.session.getSnapshot().status, 'completed');
});
