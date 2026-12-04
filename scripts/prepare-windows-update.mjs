#!/usr/bin/env node
// Release-time verification only. Installed apps use Tauri's native verifier.
import { createHash, createPublicKey, verify } from 'node:crypto';
import { existsSync, readFileSync, readdirSync, mkdirSync, copyFileSync, writeFileSync } from 'node:fs';
import { resolve, basename } from 'node:path';
import { pathToFileURL } from 'node:url';

export function verifyUpdate(data, encodedSignature, encodedPublicKey, version) {
  const keyLines = Buffer.from(encodedPublicKey.trim(), 'base64').toString('utf8').trim().split(/\r?\n/);
  const lines = Buffer.from(encodedSignature.trim(), 'base64').toString('utf8').trim().split(/\r?\n/);
  if (keyLines.length !== 2 || lines.length !== 4 || !lines[2].startsWith('trusted comment: ')) throw new Error('Invalid minisign format');
  const key = Buffer.from(keyLines[1], 'base64');
  const signature = Buffer.from(lines[1], 'base64');
  if (key.length !== 42 || signature.length !== 74 || !key.subarray(2, 10).equals(signature.subarray(2, 10))) throw new Error('Invalid signing key');
  const algorithm = signature.subarray(0, 2).toString('ascii');
  if (!['Ed', 'ED'].includes(algorithm)) throw new Error('Unsupported signature algorithm');
  const publicKey = createPublicKey({ key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), key.subarray(10)]), type: 'spki', format: 'der' });
  const body = algorithm === 'ED' ? createHash('blake2b512').update(data).digest() : data;
  const trustedComment = lines[2].slice('trusted comment: '.length);
  if (!verify(null, body, publicKey, signature.subarray(10)) || !verify(null, Buffer.concat([signature.subarray(10), Buffer.from(trustedComment)]), publicKey, Buffer.from(lines[3], 'base64'))) throw new Error('Invalid update signature');
  const signedVersion = trustedComment.split('\t').find(field => field.startsWith('version:'))?.slice('version:'.length);
  if (signedVersion !== version) throw new Error('Signed version differs from release version');
}

function mustReject(action, label) {
  try { action(); } catch { return; }
  throw new Error(`Verification incorrectly accepted ${label}`);
}
function prepare(tag, bundleDirectory, outputDirectory) {
  const config = JSON.parse(readFileSync('windows/apps/downdone-win/src-tauri/tauri.conf.json', 'utf8'));
  const version = config.version;
  if (!/^\d+\.\d+\.\d+$/.test(version ?? '')) throw new Error('Expected an installer version X.Y.Z');
  const publicVersion = version.replace(/^(\d+\.\d+)\.0$/, '$1');
  if (tag !== `v${publicVersion}`) throw new Error('Installer and release version differ');
  const names = readdirSync(bundleDirectory).filter(name => name.endsWith('.exe'));
  if (names.length !== 1) throw new Error('Expected exactly one NSIS installer');
  const installer = resolve(bundleDirectory, names[0]);
  const data = readFileSync(installer);
  const signature = readFileSync(`${installer}.sig`, 'utf8').trim();
  const publicKey = config.plugins.updater.pubkey;
  verifyUpdate(data, signature, publicKey, version);
  const corrupted = Buffer.from(data); corrupted[Math.floor(corrupted.length / 2)] ^= 1;
  mustReject(() => verifyUpdate(corrupted, signature, publicKey, version), 'a modified installer');
  mustReject(() => verifyUpdate(data, signature, publicKey, '9999.0.0'), 'a forged version');
  const signatureLines = Buffer.from(signature, 'base64').toString('utf8').split('\n');
  signatureLines[2] = signatureLines[2].replace(`version:${version}`, 'version:9999.0.0');
  mustReject(() => verifyUpdate(data, Buffer.from(signatureLines.join('\n')).toString('base64'), publicKey, '9999.0.0'), 'a modified trusted comment');
  mkdirSync(outputDirectory, { recursive: true });
  const filename = 'DownDone-Windows-x64-setup.exe';
  copyFileSync(installer, resolve(outputDirectory, filename));
  writeFileSync(resolve(outputDirectory, `${filename}.sig`), `${signature}\n`);
  const notesPath = `.github/releases/${tag}.md`;
  const notes = existsSync(notesPath) ? readFileSync(notesPath, 'utf8') : `DownDone ${publicVersion}`;
  const platform = { signature, url: `https://github.com/nedkovsky/downdone/releases/download/${tag}/${filename}` };
  writeFileSync(resolve(outputDirectory, 'latest.json'), `${JSON.stringify({ version, notes, pub_date: new Date().toISOString(), platforms: { 'windows-x86_64': platform, 'windows-x86_64-nsis': platform } }, null, 2)}\n`);
  console.log(`Verified ${basename(installer)}: signature, signed version and tamper rejection; prepared Windows update feed.`);
}
if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) prepare(...process.argv.slice(2));
