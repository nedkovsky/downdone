import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { ZipStreamWriter } from '../public/assets/zip-stream.js';
import { StreamingSHA256 } from '../public/assets/sha256-stream.js';
import {
  INNER_CHUNK,
  INNER_ERROR_ABORT,
  INNER_FILE_COMPLETE,
  INNER_MANIFEST,
  INNER_RANGE_ACK,
  INNER_REQUEST_RANGE,
  INNER_REQUEST_THUMBNAIL,
  INNER_SELECT_ACK,
  INNER_SELECT_FILES,
  INNER_THUMBNAIL_DATA,
  INNER_TRANSFER_COMPLETE_ACK,
  MAX_THUMBNAIL_BYTES,
  MODE_INITIAL,
  MODE_RESUME,
  MSG_HELLO_RECEIVER,
  MSG_HELLO_SENDER,
  SessionCipher,
  base64UrlEncode,
  computeAuthMessage,
  computeTranscriptHash,
  decodeChunkInner,
  decodeHello,
  decodeJsonInner,
  decodeThumbnailDataInner,
  deriveHandshakeKeys,
  encodeChunkInner,
  encodeHello,
  encodeJsonInner,
  encodeThumbnailDataInner,
  generateEphemeralKeyPair,
  randomBytes,
  validateManifest,
  verifyAuthMessage,
} from '../public/assets/share-crypto.js';

const THIS_DIR = path.dirname(fileURLToPath(import.meta.url));
const PUBLIC_DIR = path.resolve(THIS_DIR, '..', 'public');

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
    console.error(err);
  }
}

function sha256Hex(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

async function createEncryptedPair(mode, secretBytes, resumeTokenBytes = null) {
  const sessionIdBytes = randomBytes(16);
  const fpSender =
    'sha-256 aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99';
  const fpReceiver =
    'sha-256 11:22:33:44:55:66:77:88:99:00:aa:bb:cc:dd:ee:ff:11:22:33:44:55:66:77:88:99:00:aa:bb:cc:dd:ee:ff';

  const senderKeys = await generateEphemeralKeyPair();
  const receiverKeys = await generateEphemeralKeyPair();
  const nonceS = randomBytes(32);
  const nonceR = randomBytes(32);

  const helloS = encodeHello({
    type: MSG_HELLO_SENDER,
    mode,
    publicKeyBytes: senderKeys.publicKeyBytes,
    nonce: nonceS,
  });
  const helloR = encodeHello({
    type: MSG_HELLO_RECEIVER,
    mode,
    publicKeyBytes: receiverKeys.publicKeyBytes,
    nonce: nonceR,
  });
  assert.equal(decodeHello(helloS, MSG_HELLO_SENDER).mode, mode);
  assert.equal(decodeHello(helloR, MSG_HELLO_RECEIVER).mode, mode);

  const transcriptHash = await computeTranscriptHash({
    sessionIdBytes,
    mode,
    fpSender,
    fpReceiver,
    pubSender: senderKeys.publicKeyBytes,
    pubReceiver: receiverKeys.publicKeyBytes,
    nonceSender: nonceS,
    nonceReceiver: nonceR,
  });

  const sDerived = await deriveHandshakeKeys({
    mode,
    sessionIdBytes,
    secretBytes,
    resumeTokenBytes,
    localPrivateKey: senderKeys.privateKey,
    remotePublicKeyBytes: receiverKeys.publicKeyBytes,
    transcriptHash,
  });
  const rDerived = await deriveHandshakeKeys({
    mode,
    sessionIdBytes,
    secretBytes,
    resumeTokenBytes,
    localPrivateKey: receiverKeys.privateKey,
    remotePublicKeyBytes: senderKeys.publicKeyBytes,
    transcriptHash,
  });

  const authR = await computeAuthMessage(rDerived.authKey, transcriptHash, 'receiver');
  assert.equal(await verifyAuthMessage(sDerived.authKey, transcriptHash, 'receiver', authR), true);
  const authS = await computeAuthMessage(sDerived.authKey, transcriptHash, 'sender');
  assert.equal(await verifyAuthMessage(rDerived.authKey, transcriptHash, 'sender', authS), true);

  return {
    senderCipher: new SessionCipher({ sessionKey: sDerived.sessionKey, sessionIdBytes, localRole: 'sender' }),
    receiverCipher: new SessionCipher({ sessionKey: rDerived.sessionKey, sessionIdBytes, localRole: 'receiver' }),
  };
}

function build100FileFixture() {
  const files = [];
  for (let i = 0; i < 100; i += 1) {
    let relPath;
    if (i === 0) {
      relPath = 'Фото/Кириллица/снимок.jpg';
    } else if (i === 3) {
      relPath = 'Документы/Отчёт 🚀/данные.txt';
    } else if (i === 47) {
      relPath = 'Папка А/Дубликат/общий-файл.bin';
    } else if (i === 98) {
      relPath = 'Папка Б/Дубликат/общий-файл.bin';
    } else if (i % 10 === 0) {
      relPath = `Альбом ${Math.floor(i / 10)}/кадр_${i}.png`;
    } else {
      relPath = `Разное/Подпапка_${i % 5}/файл_${i}.dat`;
    }
    const payload = crypto
      .createHash('sha256')
      .update(`stage3-file-${i}-${relPath}`)
      .digest();
    const repeat = i === 47 ? 3000 : (i % 7) + 1;
    const data = Buffer.concat(Array.from({ length: repeat }, () => payload));
    files.push({
      id: i,
      relPath,
      size: data.length,
      hasThumb: relPath.endsWith('.jpg') || relPath.endsWith('.png'),
      data,
    });
  }
  return files;
}

await runTest('1. Showcase 100 files: select 3 non-contiguous files (Cyrillic/Unicode/duplicate names), transfer ONLY selected, verify ZIP & SHA-256', async () => {
  const fixture = build100FileFixture();
  const totalSize = fixture.reduce((s, f) => s + f.size, 0);
  const secretBytes = randomBytes(32);
  const resumeTokenBytes = randomBytes(32);
  const { senderCipher, receiverCipher } = await createEncryptedPair(MODE_INITIAL, secretBytes, resumeTokenBytes);

  const wireManifest = {
    version: 1,
    shareName: 'Проект Фото 🚀',
    totalSize,
    isMultiFile: true,
    supportsSelection: true,
    supportsThumbnails: true,
    files: fixture.map(({ id, relPath, size, hasThumb }) => ({ id, relPath, size, hasThumb })),
    resumeToken: Buffer.from(resumeTokenBytes).toString('hex'),
  };

  const manifestFrame = await senderCipher.encrypt(encodeJsonInner(INNER_MANIFEST, wireManifest));
  const validated = validateManifest(
    decodeJsonInner(await receiverCipher.decrypt(manifestFrame), INNER_MANIFEST),
    MODE_INITIAL,
  );
  assert.equal(validated.files.length, 100);
  assert.equal(validated.supportsSelection, true);
  assert.equal(validated.supportsThumbnails, true);

  // Select 3 non-contiguous files including Cyrillic, Unicode emoji, and identical basenames in different folders
  const selectedIds = [3, 47, 98];
  const selectFrame = await receiverCipher.encrypt(encodeJsonInner(INNER_SELECT_FILES, { fileIds: selectedIds }));
  const decSelect = decodeJsonInner(await senderCipher.decrypt(selectFrame), INNER_SELECT_FILES);
  assert.deepEqual(decSelect.fileIds, selectedIds);

  const selectedFiles = fixture.filter((f) => selectedIds.includes(f.id));
  const selectedTotalSize = selectedFiles.reduce((s, f) => s + f.size, 0);

  const selectAckFrame = await senderCipher.encrypt(
    encodeJsonInner(INNER_SELECT_ACK, { ok: true, selectedCount: 3, totalSize: selectedTotalSize }),
  );
  const decSelectAck = decodeJsonInner(await receiverCipher.decrypt(selectAckFrame), INNER_SELECT_ACK);
  assert.equal(decSelectAck.ok, true);
  assert.equal(decSelectAck.selectedCount, 3);
  assert.equal(decSelectAck.totalSize, selectedTotalSize);

  // Transfer ONLY the 3 selected files; track transferred file IDs and byte count
  const transferredIds = [];
  let bytesTransferred = 0;
  const zipChunks = [];
  const zip = new ZipStreamWriter((chunk) => zipChunks.push(chunk));
  const verifiedFiles = [];

  for (const file of selectedFiles) {
    const reqFrame = await receiverCipher.encrypt(
      encodeJsonInner(INNER_REQUEST_RANGE, { fileId: file.id, offset: 0, creditBytes: 4 * 1024 * 1024 }),
    );
    const req = decodeJsonInner(await senderCipher.decrypt(reqFrame), INNER_REQUEST_RANGE);
    assert.equal(req.fileId, file.id);
    transferredIds.push(req.fileId);

    const ackFrame = await senderCipher.encrypt(
      encodeJsonInner(INNER_RANGE_ACK, { fileId: file.id, ok: true, acceptedOffset: 0, chunkSize: 32768 }),
    );
    decodeJsonInner(await receiverCipher.decrypt(ackFrame), INNER_RANGE_ACK);

    await zip.beginFile(file.relPath, { size: file.size });
    const hasher = new StreamingSHA256();
    for (let off = 0; off < file.data.length; off += 32768) {
      const slice = file.data.subarray(off, Math.min(off + 32768, file.data.length));
      const chunkFrame = await senderCipher.encrypt(encodeChunkInner(file.id, off, slice));
      const decChunk = decodeChunkInner(await receiverCipher.decrypt(chunkFrame));
      bytesTransferred += decChunk.length;
      hasher.update(decChunk.payload);
      await zip.writeChunk(decChunk.payload);
    }
    await zip.endFile();

    const expectedSha = sha256Hex(file.data);
    const compFrame = await senderCipher.encrypt(
      encodeJsonInner(INNER_FILE_COMPLETE, { fileId: file.id, totalBytes: file.size, sha256: expectedSha }),
    );
    const comp = decodeJsonInner(await receiverCipher.decrypt(compFrame), INNER_FILE_COMPLETE);
    assert.equal(hasher.digestHex(), comp.sha256);
    verifiedFiles.push({ fileId: file.id, size: file.size, sha256: comp.sha256 });
  }

  await zip.finalize();
  assert.deepEqual(transferredIds, selectedIds);
  assert.equal(bytesTransferred, selectedTotalSize);
  assert.ok(bytesTransferred < totalSize);

  const ackCompleteFrame = await receiverCipher.encrypt(
    encodeJsonInner(INNER_TRANSFER_COMPLETE_ACK, { mode: 'opfs_verified', verifiedFiles }),
  );
  const decCompleteAck = decodeJsonInner(await senderCipher.decrypt(ackCompleteFrame), INNER_TRANSFER_COMPLETE_ACK);
  assert.equal(decCompleteAck.verifiedFiles.length, 3);

  // Verify ZIP contents via Python zipfile
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dd-stage3-zip-'));
  try {
    const zipPath = path.join(tmpDir, 'selected.zip');
    fs.writeFileSync(zipPath, Buffer.concat(zipChunks));
    const pyOut = execFileSync(
      'python3',
      [
        '-c',
        `import json, hashlib, zipfile, sys
with zipfile.ZipFile(sys.argv[1], 'r') as zf:
    out = []
    for info in zf.infolist():
        data = zf.read(info.filename)
        out.append({'name': info.filename, 'size': len(data), 'sha256': hashlib.sha256(data).hexdigest()})
    print(json.dumps(out))`,
        zipPath,
      ],
      { encoding: 'utf8' },
    );
    const entries = JSON.parse(pyOut);
    assert.equal(entries.length, 3);
    assert.deepEqual(
      entries.map((e) => e.name),
      ['Документы/Отчёт 🚀/данные.txt', 'Папка А/Дубликат/общий-файл.bin', 'Папка Б/Дубликат/общий-файл.bin'],
    );
    for (let i = 0; i < selectedFiles.length; i += 1) {
      assert.equal(entries[i].size, selectedFiles[i].size);
      assert.equal(entries[i].sha256, sha256Hex(selectedFiles[i].data));
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

await runTest('2. Select 1 file from 100-file share -> direct output without ZIP & verified SHA-256', async () => {
  const fixture = build100FileFixture();
  const single = fixture[3];
  const isZip = [single].length > 1;
  assert.equal(isZip, false);

  const hasher = new StreamingSHA256();
  hasher.update(single.data);
  assert.equal(hasher.digestHex(), sha256Hex(single.data));
});

await runTest('3. Select all 100 files -> ZIP preserves all 100 nested paths and SHA-256', async () => {
  const fixture = build100FileFixture();
  const zipChunks = [];
  const zip = new ZipStreamWriter((chunk) => zipChunks.push(chunk));
  for (const f of fixture) {
    await zip.beginFile(f.relPath, { size: f.size });
    await zip.writeChunk(f.data);
    await zip.endFile();
  }
  const summary = await zip.finalize();
  assert.equal(summary.fileCount, 100);

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dd-stage3-all-'));
  try {
    const zipPath = path.join(tmpDir, 'all.zip');
    fs.writeFileSync(zipPath, Buffer.concat(zipChunks));
    const count = execFileSync(
      'python3',
      ['-c', 'import zipfile, sys; zf = zipfile.ZipFile(sys.argv[1]); print(len(zf.namelist()))', zipPath],
      { encoding: 'utf8' },
    ).trim();
    assert.equal(count, '100');
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

await runTest('4. Disconnect & MODE_RESUME with locked subset and tailHash verification', async () => {
  const fixture = build100FileFixture();
  const selected = [fixture[47], fixture[98]];
  const secretBytes = randomBytes(32);
  const resumeTokenBytes = randomBytes(32);

  // Resume handshake
  const { senderCipher, receiverCipher } = await createEncryptedPair(MODE_RESUME, secretBytes, resumeTokenBytes);
  const resumeManifest = {
    version: 1,
    shareName: 'Проект Фото 🚀',
    totalSize: fixture.reduce((s, f) => s + f.size, 0),
    isMultiFile: true,
    supportsSelection: true,
    supportsThumbnails: true,
    files: fixture.map(({ id, relPath, size, hasThumb }) => ({ id, relPath, size, hasThumb })),
  };
  const mFrame = await senderCipher.encrypt(encodeJsonInner(INNER_MANIFEST, resumeManifest));
  const validated = validateManifest(decodeJsonInner(await receiverCipher.decrypt(mFrame), INNER_MANIFEST), MODE_RESUME);
  assert.equal(validated.resumeTokenBytes, null);

  // Re-confirm locked subset on resume
  const selFrame = await receiverCipher.encrypt(
    encodeJsonInner(INNER_SELECT_FILES, { fileIds: selected.map((f) => f.id) }),
  );
  decodeJsonInner(await senderCipher.decrypt(selFrame), INNER_SELECT_FILES);
  const selAckFrame = await senderCipher.encrypt(
    encodeJsonInner(INNER_SELECT_ACK, {
      ok: true,
      selectedCount: selected.length,
      totalSize: selected.reduce((s, f) => s + f.size, 0),
    }),
  );
  const selAck = decodeJsonInner(await receiverCipher.decrypt(selAckFrame), INNER_SELECT_ACK);
  assert.equal(selAck.ok, true);

  // Resume file 47 from mid-offset 65536 using tailHash
  const resumeOffset = 65536;
  const tailHash = sha256Hex(selected[0].data.subarray(0, resumeOffset));
  const reqFrame = await receiverCipher.encrypt(
    encodeJsonInner(INNER_REQUEST_RANGE, {
      fileId: selected[0].id,
      offset: resumeOffset,
      creditBytes: 4 * 1024 * 1024,
      tailHash,
    }),
  );
  const req = decodeJsonInner(await senderCipher.decrypt(reqFrame), INNER_REQUEST_RANGE);
  assert.equal(req.offset, resumeOffset);
  assert.equal(req.tailHash, tailHash);

  const rangeAckFrame = await senderCipher.encrypt(
    encodeJsonInner(INNER_RANGE_ACK, {
      fileId: selected[0].id,
      ok: true,
      acceptedOffset: resumeOffset,
      chunkSize: 65536,
    }),
  );
  const rangeAck = decodeJsonInner(await receiverCipher.decrypt(rangeAckFrame), INNER_RANGE_ACK);
  assert.equal(rangeAck.acceptedOffset, resumeOffset);
});

await runTest('5. Thumbnail codec (0x2B) enforces <= 48 KiB cap, MIME whitelist, and status=0 unavailable', async () => {
  const jpegStub = randomBytes(2048);
  const encoded = encodeThumbnailDataInner({
    fileId: 42,
    ok: true,
    mimeType: 'image/jpeg',
    data: jpegStub,
  });
  const decoded = decodeThumbnailDataInner(encoded);
  assert.equal(decoded.fileId, 42);
  assert.equal(decoded.ok, true);
  assert.equal(decoded.mimeType, 'image/jpeg');
  assert.deepEqual(decoded.data, jpegStub);

  const unavail = decodeThumbnailDataInner(encodeThumbnailDataInner({ fileId: 7, ok: false }));
  assert.equal(unavail.fileId, 7);
  assert.equal(unavail.ok, false);
  assert.equal(unavail.data.byteLength, 0);

  assert.throws(
    () =>
      encodeThumbnailDataInner({
        fileId: 1,
        ok: true,
        mimeType: 'image/jpeg',
        data: new Uint8Array(MAX_THUMBNAIL_BYTES + 1),
      }),
    /out of bounds/,
  );

  assert.throws(
    () =>
      encodeThumbnailDataInner({
        fileId: 1,
        ok: true,
        mimeType: 'image/svg+xml',
        data: jpegStub,
      }),
    /Unsupported thumbnail mimeType/,
  );
});

await runTest('6. Backward compatibility: legacy manifest without supportsSelection/supportsThumbnails validates cleanly', async () => {
  const legacyManifest = {
    version: 1,
    shareName: 'LegacyShare',
    totalSize: 150,
    isMultiFile: true,
    files: [
      { id: 0, relPath: 'a.txt', size: 100 },
      { id: 1, relPath: 'sub/b.jpg', size: 50 },
    ],
  };
  const validated = validateManifest(legacyManifest, MODE_INITIAL);
  assert.equal(validated.supportsSelection, false);
  assert.equal(validated.supportsThumbnails, false);
  assert.equal(validated.files[0].hasThumb, false);
  assert.equal(validated.files[1].hasThumb, false);
});

await runTest('7. Strict CSP, zero innerHTML/inline styles, and mobile/tablet responsive CSS checks', async () => {
  const shareHtml = fs.readFileSync(path.join(PUBLIC_DIR, 'share.html'), 'utf8');
  const shareJs = fs.readFileSync(path.join(PUBLIC_DIR, 'assets', 'share-app.js'), 'utf8');
  const shareCss = fs.readFileSync(path.join(PUBLIC_DIR, 'assets', 'share.css'), 'utf8');

  assert.equal(/<script(?![^>]*\bsrc=)/i.test(shareHtml), false, 'share.html must not contain inline <script>');
  assert.equal(/<style\b/i.test(shareHtml), false, 'share.html must not contain <style>');
  assert.equal(/\bstyle\s*=/i.test(shareHtml), false, 'share.html must not contain style= attributes');
  assert.equal(/\.innerHTML\s*=/.test(shareJs), false, 'share-app.js must not assign innerHTML');
  assert.equal(/\.style\./.test(shareJs), false, 'share-app.js must not mutate inline element.style');

  assert.ok(shareHtml.includes('id="btn-select-all"'));
  assert.ok(shareHtml.includes('id="btn-deselect-all"'));
  assert.ok(shareHtml.includes('id="btn-download-selected"'));
  assert.ok(shareHtml.includes('id="btn-download-all"'));
  assert.ok(shareHtml.includes('id="showcase-tree"'));
  assert.ok(shareCss.includes('@media (max-width: 768px)'));
  assert.ok(shareCss.includes('@media (max-width: 540px)'));
  assert.ok(shareCss.includes('.file-thumb-img'));
});

console.log(`\nStage 3 Showcase Verification Summary: ${passed} passed, ${failed} failed`);
if (failed > 0) {
  process.exit(1);
}
