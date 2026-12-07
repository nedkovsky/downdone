#!/usr/bin/env node
/**
 * Sign or verify Vendor/components-manifest.json using Ed25519 (Sparkle EdDSA key).
 *
 * Domain-separated message:
 *   "DownDone-Components-Manifest-v1\n" + raw manifest bytes
 *
 * Usage:
 *   printf '%s\n' "$SPARKLE_EDDSA_PRIVATE_KEY" | node scripts/sign-components-manifest.mjs sign Vendor/components-manifest.json components-manifest.json.sig
 *   node scripts/sign-components-manifest.mjs verify Vendor/components-manifest.json components-manifest.json.sig
 */
import crypto from 'node:crypto';
import fs from 'node:fs';

const DOMAIN_PREFIX = Buffer.from('DownDone-Components-Manifest-v1\n', 'utf8');
const EXPECTED_PUBLIC_KEY_B64 = 'HGmaOWmur8eYfHwmWUHesLdf/6luBF92cTuHYpHCHV0=';
const PKCS8_ED25519_PREFIX = Buffer.from('302e020100300506032b657004220420', 'hex');
const SPKI_ED25519_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');

const ALLOWED_HOSTS = new Set([
  'downloads.rclone.org',
  'github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
  'ffmpeg.martin-riedl.de',
]);
const HEX64 = /^[0-9a-f]{64}$/;

function validateManifest(raw) {
  let parsed;
  try {
    parsed = JSON.parse(raw.toString('utf8'));
  } catch (e) {
    throw new Error(`Invalid manifest JSON: ${e.message}`);
  }
  if (parsed.schemaVersion !== 1) throw new Error('schemaVersion must be 1');
  if (!Number.isInteger(parsed.revision) || parsed.revision < 1) {
    throw new Error('revision must be a positive integer');
  }
  if (typeof parsed.publishedAt !== 'string' || !parsed.publishedAt) {
    throw new Error('publishedAt must be a non-empty ISO-8601 string');
  }
  if (!parsed.platforms || typeof parsed.platforms !== 'object') {
    throw new Error('platforms must be an object');
  }
  for (const platform of ['macos-arm64', 'windows-x64']) {
    const entries = parsed.platforms[platform];
    if (!entries || typeof entries !== 'object') {
      throw new Error(`Missing platform section: ${platform}`);
    }
    for (const [id, entry] of Object.entries(entries)) {
      if (typeof entry.version !== 'string' || !entry.version.trim()) {
        throw new Error(`${platform}.${id}: missing version`);
      }
      const url = new URL(entry.url);
      if (url.protocol !== 'https:' || !ALLOWED_HOSTS.has(url.hostname)) {
        throw new Error(`${platform}.${id}: untrusted URL ${entry.url}`);
      }
      if (!HEX64.test(entry.archiveSha256)) {
        throw new Error(`${platform}.${id}: invalid archiveSha256`);
      }
      if (entry.binarySha256 !== null && !HEX64.test(entry.binarySha256)) {
        throw new Error(`${platform}.${id}: invalid binarySha256`);
      }
      if (entry.archiveMember !== null && (typeof entry.archiveMember !== 'string' || entry.archiveMember.includes('..') || entry.archiveMember.startsWith('/'))) {
        throw new Error(`${platform}.${id}: invalid archiveMember`);
      }
      if (!Number.isInteger(entry.sizeLimit) || entry.sizeLimit < 1024 || entry.sizeLimit > 300 * 1024 * 1024) {
        throw new Error(`${platform}.${id}: invalid sizeLimit`);
      }
    }
  }
  return parsed;
}

function makePublicKey(base64Pub) {
  const rawPub = Buffer.from(base64Pub.trim(), 'base64');
  if (rawPub.length !== 32) throw new Error('Public key must be 32 raw Ed25519 bytes');
  return crypto.createPublicKey({
    key: Buffer.concat([SPKI_ED25519_PREFIX, rawPub]),
    format: 'der',
    type: 'spki',
  });
}

function makePrivateKeyFromSparkleSecret(secretText) {
  const trimmed = secretText.trim();
  const decoded = Buffer.from(trimmed, 'base64');
  if (decoded.length !== 32 && decoded.length !== 64) {
    throw new Error(`Unsupported Ed25519 key length: ${decoded.length} bytes`);
  }
  const seed = decoded.subarray(0, 32);
  const privateKey = crypto.createPrivateKey({
    key: Buffer.concat([PKCS8_ED25519_PREFIX, seed]),
    format: 'der',
    type: 'pkcs8',
  });
  const derivedPub = crypto.createPublicKey(privateKey);
  const spki = derivedPub.export({ format: 'der', type: 'spki' });
  const rawPub = spki.subarray(spki.length - 32);
  const derivedB64 = rawPub.toString('base64');
  const expectedPub = process.env.COMPONENTS_PUBLIC_KEY_B64 || EXPECTED_PUBLIC_KEY_B64;
  if (derivedB64 !== expectedPub) {
    throw new Error(`Private key public counterpart (${derivedB64}) does not match expected public key (${expectedPub})`);
  }
  return { privateKey, publicKey: derivedPub };
}

function main() {
  const [mode, manifestPath, sigPath] = process.argv.slice(2);
  if (!mode || !manifestPath || (mode !== 'validate' && !sigPath)) {
    console.error('Usage: sign-components-manifest.mjs <validate|sign|verify> <manifest.json> [manifest.json.sig]');
    process.exit(2);
  }
  const manifestBytes = fs.readFileSync(manifestPath);
  const manifest = validateManifest(manifestBytes);
  const signedPayload = Buffer.concat([DOMAIN_PREFIX, manifestBytes]);

  if (mode === 'validate') {
    console.log(`Manifest valid (schema v${manifest.schemaVersion}, revision ${manifest.revision})`);
    return;
  }

  if (mode === 'sign') {
    const secret = fs.readFileSync(0, 'utf8');
    if (!secret.trim()) throw new Error('Expected Ed25519 private key on stdin');
    const { privateKey, publicKey } = makePrivateKeyFromSparkleSecret(secret);
    const sig = crypto.sign(null, signedPayload, privateKey);
    if (sig.length !== 64 || !crypto.verify(null, signedPayload, publicKey, sig)) {
      throw new Error('Self-verification of generated signature failed');
    }
    fs.writeFileSync(sigPath, sig.toString('base64') + '\n', 'utf8');
    console.log(`Signed manifest revision ${manifest.revision} -> ${sigPath}`);
    return;
  }

  if (mode === 'verify') {
    const expectedPub = process.env.COMPONENTS_PUBLIC_KEY_B64 || EXPECTED_PUBLIC_KEY_B64;
    const publicKey = makePublicKey(expectedPub);
    const sigB64 = fs.readFileSync(sigPath, 'utf8').trim();
    const sig = Buffer.from(sigB64, 'base64');
    if (sig.length !== 64 || !crypto.verify(null, signedPayload, publicKey, sig)) {
      throw new Error('Ed25519 signature verification FAILED');
    }
    console.log(`Verified manifest revision ${manifest.revision} against ${expectedPub}`);
    return;
  }

  throw new Error(`Unknown mode: ${mode}`);
}

main();
