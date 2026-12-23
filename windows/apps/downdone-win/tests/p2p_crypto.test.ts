import test from 'node:test';
import assert from 'node:assert/strict';
import * as tsCrypto from '../src/p2p/crypto.ts';
// Interop against the canonical server web-receiver reference implementation
// @ts-expect-error untyped ESM JS module in Server/signaling
import * as refCrypto from '../../../../Server/signaling/public/assets/share-crypto.js';

const SENDER_SDP = [
  'v=0',
  'o=- 1 2 IN IP4 127.0.0.1',
  'a=fingerprint:sha-256 AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99',
  'm=application 9 UDP/DTLS/SCTP webrtc-datachannel',
].join('\r\n');

const RECEIVER_SDP = [
  'v=0',
  'o=- 3 4 IN IP4 127.0.0.1',
  'a=fingerprint:sha-256 11:22:33:44:55:66:77:88:99:00:AA:BB:CC:DD:EE:FF:11:22:33:44:55:66:77:88:99:00:AA:BB:CC:DD:EE:FF',
  'm=application 9 UDP/DTLS/SCTP webrtc-datachannel',
].join('\r\n');

test('DownDone-P2P-v1 transcript hash, HKDF keys, HMAC auth, and AES-GCM interop with share-crypto.js', async () => {
  const sessionIdBytes = tsCrypto.randomBytes(16);
  const secretBytes = tsCrypto.randomBytes(32);
  const nonceSender = tsCrypto.randomBytes(32);
  const nonceReceiver = tsCrypto.randomBytes(32);

  // Sender uses TypeScript implementation; receiver uses reference share-crypto.js
  const senderKp = await tsCrypto.generateEphemeralKeyPair();
  const receiverKp = await refCrypto.generateEphemeralKeyPair();

  const fpSender = tsCrypto.extractDtlsFingerprint(SENDER_SDP);
  const fpReceiver = refCrypto.extractDtlsFingerprint(RECEIVER_SDP);
  assert.equal(fpSender, refCrypto.extractDtlsFingerprint(SENDER_SDP));
  assert.equal(fpReceiver, tsCrypto.extractDtlsFingerprint(RECEIVER_SDP));

  // HELLO wire encode/decode interop
  const helloSenderBytes = tsCrypto.encodeHello({
    type: tsCrypto.MSG_HELLO_SENDER,
    mode: tsCrypto.MODE_INITIAL,
    publicKeyBytes: senderKp.publicKeyBytes,
    nonce: nonceSender,
  });
  const decodedSenderHello = refCrypto.decodeHello(helloSenderBytes, refCrypto.MSG_HELLO_SENDER);
  assert.deepEqual(decodedSenderHello.publicKeyBytes, senderKp.publicKeyBytes);
  assert.deepEqual(decodedSenderHello.nonce, nonceSender);

  const helloReceiverBytes = refCrypto.encodeHello({
    type: refCrypto.MSG_HELLO_RECEIVER,
    mode: refCrypto.MODE_INITIAL,
    publicKeyBytes: receiverKp.publicKeyBytes,
    nonce: nonceReceiver,
  });
  const decodedReceiverHello = tsCrypto.decodeHello(helloReceiverBytes, tsCrypto.MSG_HELLO_RECEIVER);
  assert.deepEqual(decodedReceiverHello.publicKeyBytes, receiverKp.publicKeyBytes);
  assert.deepEqual(decodedReceiverHello.nonce, nonceReceiver);

  // Transcript hash must be byte-for-byte identical
  const tsTranscript = await tsCrypto.computeTranscriptHash({
    sessionIdBytes,
    mode: tsCrypto.MODE_INITIAL,
    fpSender,
    fpReceiver,
    pubSender: senderKp.publicKeyBytes,
    pubReceiver: receiverKp.publicKeyBytes,
    nonceSender,
    nonceReceiver,
  });
  const refTranscript = await refCrypto.computeTranscriptHash({
    sessionIdBytes,
    mode: refCrypto.MODE_INITIAL,
    fpSender,
    fpReceiver,
    pubSender: senderKp.publicKeyBytes,
    pubReceiver: receiverKp.publicKeyBytes,
    nonceSender,
    nonceReceiver,
  });
  assert.deepEqual(tsTranscript, refTranscript);

  // Derive HKDF + ECDH keys on both sides
  const senderKeys = await tsCrypto.deriveHandshakeKeys({
    mode: tsCrypto.MODE_INITIAL,
    sessionIdBytes,
    secretBytes,
    localPrivateKey: senderKp.privateKey,
    remotePublicKeyBytes: receiverKp.publicKeyBytes,
    transcriptHash: tsTranscript,
  });
  const receiverKeys = await refCrypto.deriveHandshakeKeys({
    mode: refCrypto.MODE_INITIAL,
    sessionIdBytes,
    secretBytes,
    localPrivateKey: receiverKp.privateKey,
    remotePublicKeyBytes: senderKp.publicKeyBytes,
    transcriptHash: refTranscript,
  });

  // Mutual HMAC auth proofs must verify cross-implementation
  const authReceiverMsg = await refCrypto.computeAuthMessage(receiverKeys.authKey, refTranscript, 'receiver');
  assert.equal(await tsCrypto.verifyAuthMessage(senderKeys.authKey, tsTranscript, 'receiver', authReceiverMsg), true);

  const authSenderMsg = await tsCrypto.computeAuthMessage(senderKeys.authKey, tsTranscript, 'sender');
  assert.equal(await refCrypto.verifyAuthMessage(receiverKeys.authKey, refTranscript, 'sender', authSenderMsg), true);

  // Tampered auth message must fail
  const tamperedAuth = authSenderMsg.slice();
  tamperedAuth[10] ^= 0xff;
  assert.equal(await refCrypto.verifyAuthMessage(receiverKeys.authKey, refTranscript, 'sender', tamperedAuth), false);

  // Resume auth key & signaling resume proof interop
  const resumeToken = tsCrypto.randomBytes(32);
  assert.deepEqual(
    await tsCrypto.deriveResumeAuthKey(resumeToken),
    await refCrypto.deriveResumeAuthKey(resumeToken),
  );
  assert.equal(
    await tsCrypto.computeSignalingResumeProof(resumeToken, 'challenge-nonce-123'),
    await refCrypto.computeSignalingResumeProof(resumeToken, 'challenge-nonce-123'),
  );

  // AES-256-GCM SessionCipher round-trip across TS sender <-> JS receiver
  const senderCipher = new tsCrypto.SessionCipher({
    sessionKey: senderKeys.sessionKey,
    sessionIdBytes,
    localRole: 'sender',
    epoch: 0,
  });
  const receiverCipher = new refCrypto.SessionCipher({
    sessionKey: receiverKeys.sessionKey,
    sessionIdBytes,
    localRole: 'receiver',
    epoch: 0,
  });

  const manifestInner = tsCrypto.encodeJsonInner(tsCrypto.INNER_MANIFEST, {
    version: 1,
    shareName: 'hello.txt',
    totalSize: 5,
    isMultiFile: false,
    files: [{ id: 0, relPath: 'hello.txt', size: 5 }],
  });
  const frame0 = await senderCipher.encrypt(manifestInner);
  const dec0 = await receiverCipher.decrypt(frame0);
  const parsedManifest = refCrypto.decodeJsonInner(dec0, refCrypto.INNER_MANIFEST);
  assert.equal(parsedManifest.shareName, 'hello.txt');

  // Chunk encode/decode round-trip
  const chunkPayload = new Uint8Array([1, 2, 3, 4, 5]);
  const chunkInner = tsCrypto.encodeChunkInner(0, 0, chunkPayload);
  const frame1 = await senderCipher.encrypt(chunkInner);
  const dec1 = await receiverCipher.decrypt(frame1);
  const decodedChunk = refCrypto.decodeChunkInner(dec1);
  assert.equal(decodedChunk.fileId, 0);
  assert.equal(decodedChunk.offset, 0);
  assert.deepEqual(decodedChunk.payload, chunkPayload);

  // Reverse direction (receiver -> sender)
  const ackInner = refCrypto.encodeJsonInner(refCrypto.INNER_CREDIT_UPDATE, { fileId: 0, grantBytes: 1024 });
  const revFrame0 = await receiverCipher.encrypt(ackInner);
  const revDec0 = await senderCipher.decrypt(revFrame0);
  const decodedAck = tsCrypto.decodeJsonInner(revDec0, tsCrypto.INNER_CREDIT_UPDATE);
  assert.equal(decodedAck.grantBytes, 1024);

  // Sequence replay MUST be rejected
  await assert.rejects(() => receiverCipher.decrypt(frame0), /Out-of-order or replayed/);
  await assert.rejects(() => senderCipher.decrypt(revFrame0), /Out-of-order or replayed/);

  // Direction reflection MUST be rejected
  const frame2 = await senderCipher.encrypt(chunkInner);
  await assert.rejects(() => senderCipher.decrypt(frame2), /Unexpected frame direction/);
});

test('STUN-only ICE validator accepts stun: and strictly rejects turn:/turns:/credentials', () => {
  const valid = tsCrypto.validateStunOnlyIceServers([{ urls: 'stun:dd.denbych.com:3478' }]);
  assert.deepEqual(valid, [{ urls: 'stun:dd.denbych.com:3478' }]);

  assert.throws(() => tsCrypto.validateStunOnlyIceServers([{ urls: 'turn:relay.example.com:3478' }]), /STUN-only/);
  assert.throws(() => tsCrypto.validateStunOnlyIceServers([{ urls: 'turns:relay.example.com:5349' }]), /STUN-only/);
  assert.throws(
    () =>
      tsCrypto.validateStunOnlyIceServers([
        { urls: 'stun:dd.denbych.com:3478', username: 'u', credential: 'p' },
      ]),
    /credentials are forbidden/,
  );
  assert.throws(() => tsCrypto.validateStunOnlyIceServers([]), /At least one STUN/);

  // sanitizeStunOnlyIceServers drops TURN and falls back to DEFAULT_ICE_SERVERS
  assert.deepEqual(
    tsCrypto.sanitizeStunOnlyIceServers([
      { urls: 'turn:relay.example.com:3478', username: 'a', credential: 'b' },
      { urls: 'turns:relay.example.com:5349' },
    ]),
    [{ urls: 'stun:dd.denbych.com:3478' }],
  );
});

test('parseShareLink handles web URLs, deep links, and rejects invalid inputs', () => {
  const sid = tsCrypto.base64UrlEncode(tsCrypto.randomBytes(16));
  const sec = tsCrypto.base64UrlEncode(tsCrypto.randomBytes(32));

  const webParsed = tsCrypto.parseShareLink(`https://dd.denbych.com/s/${sid}#${sec}`);
  assert.equal(webParsed.sessionId, sid);
  assert.equal(webParsed.secretStr, sec);
  assert.equal(webParsed.signalingOrigin, 'https://dd.denbych.com');

  const deepParsed = tsCrypto.parseShareLink(`downdone://share?id=${sid}#${sec}`);
  assert.equal(deepParsed.sessionId, sid);
  assert.equal(deepParsed.secretStr, sec);

  assert.throws(() => tsCrypto.parseShareLink(`http://dd.denbych.com/s/${sid}#${sec}`), /UNSUPPORTED_SCHEME/);
  assert.throws(() => tsCrypto.parseShareLink(`https://evil.example.com/s/${sid}#${sec}`), /UNTRUSTED_SIGNALING_HOST/);
  assert.throws(() => tsCrypto.parseShareLink(`https://dd.denbych.com/s/${sid}`), /MISSING_SECRET/);
});

test('Initial receiver proof matches the browser and native test vector', async () => {
  const secret = Uint8Array.from({ length: 32 }, (_, index) => index + 0x20);
  const nonce = 'deadbeef0123456789';
  const proof = await tsCrypto.computeSignalingInitialProof(secret, nonce);
  assert.equal(proof, '4055ead45828e2972c45e44aeacb92ef6de49d1282bb2af7cf03bbdd43656cef');
  assert.equal(proof, await refCrypto.computeSignalingInitialProof(secret, nonce));
  assert.notEqual(proof, await tsCrypto.computeSignalingResumeProof(secret, nonce));
});

test('DownDone-P2P-v1 MODE_RESUME byte-for-byte interop with share-crypto.js', async () => {
  const sessionIdBytes = tsCrypto.randomBytes(16);
  const secretBytes = tsCrypto.randomBytes(32);
  const resumeTokenBytes = tsCrypto.randomBytes(32);
  const nonceSender = tsCrypto.randomBytes(32);
  const nonceReceiver = tsCrypto.randomBytes(32);

  // 1. deriveResumeAuthKey & computeSignalingResumeProof interop
  const tsAuthKey = await tsCrypto.deriveResumeAuthKey(resumeTokenBytes);
  const refAuthKey = await refCrypto.deriveResumeAuthKey(resumeTokenBytes);
  assert.deepEqual(tsAuthKey, refAuthKey);
  assert.equal(tsAuthKey.byteLength, 32);

  const challengeNonce = 'resume-nonce-9f8e7d6c5b4a';
  const tsProof = await tsCrypto.computeSignalingResumeProof(resumeTokenBytes, challengeNonce);
  const tsProofDirect = await tsCrypto.computeSignalingProofFromAuthKey(tsAuthKey, challengeNonce);
  const refProof = await refCrypto.computeSignalingResumeProof(resumeTokenBytes, challengeNonce);
  assert.equal(tsProof, refProof);
  assert.equal(tsProofDirect, refProof);

  // 2. HELLO encode/decode in MODE_RESUME across TS sender <-> JS receiver
  const senderKp = await tsCrypto.generateEphemeralKeyPair();
  const receiverKp = await refCrypto.generateEphemeralKeyPair();

  const fpSender = tsCrypto.extractDtlsFingerprint(SENDER_SDP);
  const fpReceiver = refCrypto.extractDtlsFingerprint(RECEIVER_SDP);

  const helloSenderBytes = tsCrypto.encodeHello({
    type: tsCrypto.MSG_HELLO_SENDER,
    mode: tsCrypto.MODE_RESUME,
    publicKeyBytes: senderKp.publicKeyBytes,
    nonce: nonceSender,
  });
  const decodedSenderHello = refCrypto.decodeHello(helloSenderBytes, refCrypto.MSG_HELLO_SENDER);
  assert.equal(decodedSenderHello.mode, refCrypto.MODE_RESUME);
  assert.deepEqual(decodedSenderHello.publicKeyBytes, senderKp.publicKeyBytes);
  assert.deepEqual(decodedSenderHello.nonce, nonceSender);

  const helloReceiverBytes = refCrypto.encodeHello({
    type: refCrypto.MSG_HELLO_RECEIVER,
    mode: refCrypto.MODE_RESUME,
    publicKeyBytes: receiverKp.publicKeyBytes,
    nonce: nonceReceiver,
  });
  const decodedReceiverHello = tsCrypto.decodeHello(helloReceiverBytes, tsCrypto.MSG_HELLO_RECEIVER);
  assert.equal(decodedReceiverHello.mode, tsCrypto.MODE_RESUME);
  assert.deepEqual(decodedReceiverHello.publicKeyBytes, receiverKp.publicKeyBytes);
  assert.deepEqual(decodedReceiverHello.nonce, nonceReceiver);

  // 3. Resume transcript hash matches share-crypto.js and differs from MODE_INITIAL
  const tsTranscript = await tsCrypto.computeTranscriptHash({
    sessionIdBytes,
    mode: tsCrypto.MODE_RESUME,
    fpSender,
    fpReceiver,
    pubSender: senderKp.publicKeyBytes,
    pubReceiver: receiverKp.publicKeyBytes,
    nonceSender,
    nonceReceiver,
  });
  const refTranscript = await refCrypto.computeTranscriptHash({
    sessionIdBytes,
    mode: refCrypto.MODE_RESUME,
    fpSender,
    fpReceiver,
    pubSender: senderKp.publicKeyBytes,
    pubReceiver: receiverKp.publicKeyBytes,
    nonceSender,
    nonceReceiver,
  });
  assert.deepEqual(tsTranscript, refTranscript);

  const initialTranscript = await tsCrypto.computeTranscriptHash({
    sessionIdBytes,
    mode: tsCrypto.MODE_INITIAL,
    fpSender,
    fpReceiver,
    pubSender: senderKp.publicKeyBytes,
    pubReceiver: receiverKp.publicKeyBytes,
    nonceSender,
    nonceReceiver,
  });
  assert.notDeepEqual(tsTranscript, initialTranscript);

  // 4. Resume HKDF + ECDH key derivation (must require 32-byte resumeTokenBytes)
  await assert.rejects(
    () =>
      tsCrypto.deriveHandshakeKeys({
        mode: tsCrypto.MODE_RESUME,
        sessionIdBytes,
        secretBytes,
        resumeTokenBytes: null,
        localPrivateKey: senderKp.privateKey,
        remotePublicKeyBytes: receiverKp.publicKeyBytes,
        transcriptHash: tsTranscript,
      }),
    /resumeTokenBytes/,
  );

  const senderKeys = await tsCrypto.deriveHandshakeKeys({
    mode: tsCrypto.MODE_RESUME,
    sessionIdBytes,
    secretBytes,
    resumeTokenBytes,
    localPrivateKey: senderKp.privateKey,
    remotePublicKeyBytes: receiverKp.publicKeyBytes,
    transcriptHash: tsTranscript,
  });
  const receiverKeys = await refCrypto.deriveHandshakeKeys({
    mode: refCrypto.MODE_RESUME,
    sessionIdBytes,
    secretBytes,
    resumeTokenBytes,
    localPrivateKey: receiverKp.privateKey,
    remotePublicKeyBytes: senderKp.publicKeyBytes,
    transcriptHash: refTranscript,
  });

  // 5. Resume HMAC auth cross-verification (and wrong resumeToken rejection)
  const authReceiverMsg = await refCrypto.computeAuthMessage(receiverKeys.authKey, refTranscript, 'receiver');
  assert.equal(await tsCrypto.verifyAuthMessage(senderKeys.authKey, tsTranscript, 'receiver', authReceiverMsg), true);

  const authSenderMsg = await tsCrypto.computeAuthMessage(senderKeys.authKey, tsTranscript, 'sender');
  assert.equal(await refCrypto.verifyAuthMessage(receiverKeys.authKey, refTranscript, 'sender', authSenderMsg), true);

  const wrongToken = tsCrypto.randomBytes(32);
  const wrongReceiverKeys = await refCrypto.deriveHandshakeKeys({
    mode: refCrypto.MODE_RESUME,
    sessionIdBytes,
    secretBytes,
    resumeTokenBytes: wrongToken,
    localPrivateKey: receiverKp.privateKey,
    remotePublicKeyBytes: senderKp.publicKeyBytes,
    transcriptHash: refTranscript,
  });
  const badAuthReceiverMsg = await refCrypto.computeAuthMessage(
    wrongReceiverKeys.authKey,
    refTranscript,
    'receiver',
  );
  assert.equal(
    await tsCrypto.verifyAuthMessage(senderKeys.authKey, tsTranscript, 'receiver', badAuthReceiverMsg),
    false,
  );

  // 6. AES-256-GCM round-trip under MODE_RESUME keys (both directions)
  const senderCipher = new tsCrypto.SessionCipher({
    sessionKey: senderKeys.sessionKey,
    sessionIdBytes,
    localRole: 'sender',
    epoch: 0,
  });
  const receiverCipher = new refCrypto.SessionCipher({
    sessionKey: receiverKeys.sessionKey,
    sessionIdBytes,
    localRole: 'receiver',
    epoch: 0,
  });

  const resumeManifestObj = {
    version: 1,
    shareName: 'resumed.bin',
    totalSize: 131072,
    isMultiFile: false,
    files: [{ id: 0, relPath: 'resumed.bin', size: 131072 }],
  };
  const manifestFrame = await senderCipher.encrypt(
    tsCrypto.encodeJsonInner(tsCrypto.INNER_MANIFEST, resumeManifestObj),
  );
  const decManifest = refCrypto.decodeJsonInner(await receiverCipher.decrypt(manifestFrame), refCrypto.INNER_MANIFEST);
  const validatedResumeManifest = tsCrypto.validateManifest(decManifest, tsCrypto.MODE_RESUME);
  assert.equal(validatedResumeManifest.shareName, 'resumed.bin');
  assert.equal(validatedResumeManifest.resumeTokenBytes, null);

  // Manifest with resumeToken MUST be rejected in MODE_RESUME, accepted in MODE_INITIAL
  const manifestWithToken = { ...resumeManifestObj, resumeToken: tsCrypto.bytesToHex(resumeTokenBytes) };
  assert.throws(
    () => tsCrypto.validateManifest(manifestWithToken, tsCrypto.MODE_RESUME),
    /only allowed in initial mode/,
  );
  assert.deepEqual(
    tsCrypto.validateManifest(manifestWithToken, tsCrypto.MODE_INITIAL).resumeTokenBytes,
    resumeTokenBytes,
  );

  // REQUEST_RANGE with offset + tailHash (receiver -> sender) and RANGE_ACK (sender -> receiver)
  const tailHash = tsCrypto.bytesToHex(tsCrypto.randomBytes(32));
  const reqFrame = await receiverCipher.encrypt(
    refCrypto.encodeJsonInner(refCrypto.INNER_REQUEST_RANGE, {
      fileId: 0,
      offset: 65536,
      creditBytes: 4 * 1024 * 1024,
      tailHash,
    }),
  );
  const decReq = tsCrypto.decodeJsonInner(await senderCipher.decrypt(reqFrame), tsCrypto.INNER_REQUEST_RANGE);
  assert.equal(decReq.offset, 65536);
  assert.equal(decReq.tailHash, tailHash);

  const ackFrame = await senderCipher.encrypt(
    tsCrypto.encodeJsonInner(tsCrypto.INNER_RANGE_ACK, {
      fileId: 0,
      ok: true,
      acceptedOffset: 65536,
      chunkSize: 65536,
    }),
  );
  const decAck = refCrypto.decodeJsonInner(await receiverCipher.decrypt(ackFrame), refCrypto.INNER_RANGE_ACK);
  assert.equal(decAck.acceptedOffset, 65536);
});

test('buildEffectiveIceServers appends backup STUN servers only when enabled and stays strictly STUN-only', () => {
  const baseOnly = tsCrypto.buildEffectiveIceServers([{ urls: 'stun:dd.denbych.com:3478' }], false);
  assert.deepEqual(baseOnly, [{ urls: 'stun:dd.denbych.com:3478' }]);

  const withBackup = tsCrypto.buildEffectiveIceServers(
    [{ urls: 'stun:dd.denbych.com:3478' }, { urls: 'stun:stun.cloudflare.com:3478' }],
    true,
  );
  assert.equal(withBackup.length, 4);
  assert.deepEqual(withBackup, [
    { urls: 'stun:dd.denbych.com:3478' },
    { urls: 'stun:stun.cloudflare.com:3478' },
    { urls: 'stun:stun.l.google.com:19302' },
    { urls: 'stun:stun1.l.google.com:19302' },
  ]);

  assert.throws(
    () => tsCrypto.buildEffectiveIceServers([{ urls: 'turn:relay.example.com:3478' }], false),
    /STUN-only/,
  );
  assert.throws(
    () => tsCrypto.buildEffectiveIceServers([{ urls: 'turn:relay.example.com:3478' }], true),
    /STUN-only/,
  );
});

test('isTcpIceCandidate distinguishes TCP and UDP ICE candidates', () => {
  assert.equal(
    tsCrypto.isTcpIceCandidate('candidate:1 1 tcp 1518280447 192.168.1.2 9 typ host tcptype active'),
    true,
  );
  assert.equal(
    tsCrypto.isTcpIceCandidate('a=candidate:2 1 TCP 1518280447 192.168.1.2 50000 typ host tcptype passive'),
    true,
  );
  assert.equal(
    tsCrypto.isTcpIceCandidate('candidate:3 1 udp 2122260223 192.168.1.2 54321 typ host'),
    false,
  );
  assert.equal(tsCrypto.isTcpIceCandidate(''), false);
  assert.equal(tsCrypto.isTcpIceCandidate(null), false);
  assert.equal(tsCrypto.isTcpIceCandidate(undefined), false);
});

test('needsP2pConnectivityHint checks P2P and torrent methods accurately', () => {
  const allOff = {
    enableIceTcp: false,
    enableExtraStunServers: false,
    enablePortMapping: false,
    enableIpv6: false,
  };
  assert.equal(tsCrypto.needsP2pConnectivityHint(allOff, 'p2p'), true);
  assert.equal(tsCrypto.needsP2pConnectivityHint(allOff, 'torrent'), true);

  const partial = {
    enableIceTcp: true,
    enableExtraStunServers: false,
    enablePortMapping: true,
    enableIpv6: false,
  };
  assert.equal(tsCrypto.needsP2pConnectivityHint(partial, 'p2p'), true);
  assert.equal(tsCrypto.needsP2pConnectivityHint(partial, 'torrent'), true);

  const torrentOnlyOn = {
    enableIceTcp: false,
    enableExtraStunServers: false,
    enablePortMapping: true,
    enableIpv6: true,
  };
  assert.equal(tsCrypto.needsP2pConnectivityHint(torrentOnlyOn, 'p2p'), true);
  assert.equal(tsCrypto.needsP2pConnectivityHint(torrentOnlyOn, 'torrent'), false);

  const allOn = {
    enableIceTcp: true,
    enableExtraStunServers: true,
    enablePortMapping: true,
    enableIpv6: true,
  };
  assert.equal(tsCrypto.needsP2pConnectivityHint(allOn, 'p2p'), false);
  assert.equal(tsCrypto.needsP2pConnectivityHint(allOn, 'torrent'), false);
});
