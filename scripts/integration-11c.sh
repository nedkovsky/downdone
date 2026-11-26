#!/bin/bash
# integration-11c.sh — реальная end-to-end интеграция Stage 11C + 11B + 11D:
# DownDone Native Swift (P2PShareSessionManager + P2PSenderProtocolSession +
# P2PLibDataChannelTransport + libdatachannel.a + OpenSSL.framework)
#   -> Server/signaling (локальный HTTP+WS)
#   -> Реальный Headless Google Chrome (public/share.html + WebCrypto + OPFS Worker)
#
# Проверяет:
#   1. Реальную WebRTC DataChannel (DTLS/SCTP) передачу файла 5 MiB.
#   2. Точное совпадение SHA-256 файла в Chrome OPFS.
#   3. Подтверждение TRANSFER_COMPLETE_ACK -> COMPLETE на сервере сигналинга.
#   4. Сжигание одноразовой ссылки (второй получатель получает SESSION_COMPLETED).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

CHROME_BIN="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
if [[ ! -x "$CHROME_BIN" ]]; then
    echo "ОШИБКА: Google Chrome не найден по пути $CHROME_BIN" >&2
    exit 1
fi
command -v node >/dev/null || { echo "ОШИБКА: node не найден" >&2; exit 1; }
command -v swiftc >/dev/null || { echo "ОШИБКА: swiftc не найден" >&2; exit 1; }

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/downdone-integration-11c-XXXXXX")"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p build/verify
SENDER_BIN="$REPO_ROOT/build/verify/integration-11c-sender"
MAIN_SWIFT="$TMP_DIR/Integration11CSenderMain.swift"

cat > "$MAIN_SWIFT" <<'SWIFT'
import Foundation

@main
struct Integration11CSenderMain {
    @MainActor
    static func main() async {
        setbuf(stdout, nil)
        setbuf(stderr, nil)

        let args = CommandLine.arguments
        guard args.count >= 3,
              let baseURL = URL(string: args[1]) else {
            fputs("Usage: integration-11c-sender <baseURL> <filePath>\n", stderr)
            exit(2)
        }
        let fileURL = URL(fileURLWithPath: args[2])

        guard P2PDefaultTransport.isWebRTCLinked else {
            fputs("ERROR: DOWNDONE_WEBRTC_LINKED is not enabled\n", stderr)
            exit(3)
        }

        let manager = P2PShareSessionManager(baseURL: baseURL)
        do {
            let item = try await manager.createShare(from: [fileURL])
            print("SHARE_URL=\(item.shareableURL.absoluteString)")
            print("SESSION_ID=\(item.sessionId)")

            var lastState = ""
            let deadline = Date().addingTimeInterval(60)
            while Date() < deadline {
                if let current = manager.sessions.first(where: { $0.id == item.id }) {
                    let st = "\(current.state.title)|\(current.bytesSent)|\(current.errorMessage ?? "")"
                    if st != lastState {
                        lastState = st
                        fputs("[SwiftSender] \(st)\n", stderr)
                    }
                    switch current.state {
                    case .completed:
                        print("SENDER_COMPLETED=true")
                        manager.shutdownAll()
                        exit(0)
                    case .failed(let msg):
                        fputs("SENDER_FAILED=\(msg)\n", stderr)
                        manager.shutdownAll()
                        exit(4)
                    case .revoked:
                        fputs("SENDER_REVOKED\n", stderr)
                        manager.shutdownAll()
                        exit(5)
                    case .expired:
                        fputs("SENDER_EXPIRED\n", stderr)
                        manager.shutdownAll()
                        exit(6)
                    default:
                        break
                    }
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            fputs("SENDER_TIMEOUT\n", stderr)
            manager.shutdownAll()
            exit(7)
        } catch {
            fputs("SENDER_ERROR=\(error.localizedDescription)\n", stderr)
            exit(8)
        }
    }
}
SWIFT

echo "== 1/3. Компиляция standalone Swift-отправителя с libdatachannel.a + OpenSSL.framework"
swiftc -swift-version 6 -O \
    -DDOWNDONE_WEBRTC_LINKED \
    -I "$REPO_ROOT/Vendor/WebRTC/include" \
    -L "$REPO_ROOT/Vendor/WebRTC" \
    -F "$REPO_ROOT/Vendor/WebRTC" \
    -ldatachannel \
    -lc++ \
    -framework OpenSSL \
    -Xlinker -rpath -Xlinker "$REPO_ROOT/Vendor/WebRTC" \
    -o "$SENDER_BIN" \
    "$MAIN_SWIFT" \
    DownDone/Models/RemoteFile.swift \
    DownDone/Models/RemoteConnection.swift \
    DownDone/Models/Provider.swift \
    DownDone/Models/StorageItem.swift \
    DownDone/Models/ResolvedLink.swift \
    DownDone/Models/DownloadEngineKind.swift \
    DownDone/Models/DownloadJob.swift \
    DownDone/Models/PublicResource.swift \
    DownDone/Models/MediaMetadata.swift \
    DownDone/Models/TorrentMetadata.swift \
    DownDone/Models/P2PShareModels.swift \
    DownDone/Services/PublicURLPolicy.swift \
    DownDone/Services/SleepPreventer.swift \
    DownDone/Services/Platform/SleepProtection.swift \
    DownDone/Services/P2PCryptoProtocol.swift \
    DownDone/Services/P2PFileManifest.swift \
    DownDone/Services/P2PTransport.swift \
    DownDone/Services/P2PLibDataChannelTransport.swift \
    DownDone/Services/P2PSignalingClient.swift \
    DownDone/Services/P2PTransferCore.swift \
    DownDone/Services/P2PShareSessionManager.swift \
    DownDone/Utilities/Formatters.swift

echo "  OK: $SENDER_BIN"

echo "== 2/3. Подготовка тестового файла 5 MiB"
TEST_FILE="$TMP_DIR/downdone-5mib-test.bin"
node -e "
const fs = require('node:fs');
const crypto = require('node:crypto');
const buf = crypto.randomBytes(5 * 1024 * 1024);
fs.writeFileSync(process.argv[1], buf);
console.log('  size=' + buf.length + ' sha256=' + crypto.createHash('sha256').update(buf).digest('hex'));
" "$TEST_FILE"

echo "== 3/3. Запуск Server/signaling + Swift Sender + Headless Chrome (share.html -> OPFS)"
DRIVER_MJS="$TMP_DIR/driver.mjs"
cat > "$DRIVER_MJS" <<'MJS'
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [repoRoot, senderBin, testFile, chromeBin, tmpDir] = process.argv.slice(2);
const serverMod = await import(pathToFileURL(path.join(repoRoot, 'Server/signaling/src/server.mjs')).href);
const { createSignalingServer } = serverMod;

const expectedBuf = fs.readFileSync(testFile);
const expectedSha256 = crypto.createHash('sha256').update(expectedBuf).digest('hex');
const expectedSize = expectedBuf.length;

function httpGetJson(url) {
  return new Promise((resolve, reject) => {
    http.get(url, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));
        } catch (err) {
          reject(err);
        }
      });
    }).on('error', reject);
  });
}

class CDPClient {
  constructor(wsUrl) {
    this.ws = new WebSocket(wsUrl);
    this.nextId = 1;
    this.pending = new Map();
    this.ready = new Promise((resolve, reject) => {
      this.ws.addEventListener('open', () => resolve());
      this.ws.addEventListener('error', (e) => reject(new Error(`CDP WS error: ${e.message || 'unknown'}`)));
    });
    this.ws.addEventListener('message', (ev) => {
      const msg = JSON.parse(String(ev.data));
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(`CDP error ${msg.error.code}: ${msg.error.message}`));
        else resolve(msg.result);
      }
    });
    this.ws.addEventListener('close', () => {
      for (const { reject } of this.pending.values()) {
        reject(new Error('CDP WebSocket closed'));
      }
      this.pending.clear();
    });
  }

  async call(method, params = {}, timeoutMs = 15_000) {
    await this.ready;
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) {
          reject(new Error(`CDP timeout on ${method}`));
        }
      }, timeoutMs);
      this.pending.set(id, {
        resolve: (v) => { clearTimeout(timer); resolve(v); },
        reject: (e) => { clearTimeout(timer); reject(e); },
      });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  async eval(expression) {
    const res = await this.call('Runtime.evaluate', {
      expression,
      awaitPromise: true,
      returnByValue: true,
    });
    if (res.exceptionDetails) {
      throw new Error(`JS exception: ${res.exceptionDetails.text} ${JSON.stringify(res.exceptionDetails.exception || {})}`);
    }
    return res.result?.value;
  }

  close() {
    try { this.ws.close(); } catch {}
  }
}

const signaling = createSignalingServer({
  iceServers: [],
  pingIntervalMs: 0,
  sweepIntervalMs: 0,
  logger: () => {},
});
await signaling.start(0, '127.0.0.1');
const sigPort = signaling.address().port;
const baseUrl = `http://127.0.0.1:${sigPort}`;
console.log(`  Signaling listening on ${baseUrl}`);

let senderProc = null;
let chromeProc = null;
let cdp = null;

try {
  // 1. Start Native Swift Sender
  senderProc = spawn(senderBin, [baseUrl, testFile], {
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let senderStderr = '';
  senderProc.stderr.on('data', (d) => {
    const s = d.toString('utf8');
    senderStderr += s;
    process.stdout.write(s);
  });

  let shareUrl = null;
  let sessionId = null;
  let senderCompleted = false;
  let senderStdoutBuf = '';

  const senderUrlPromise = new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`Sender startup timeout. stderr=${senderStderr}`)), 15_000);
    senderProc.stdout.on('data', (chunk) => {
      senderStdoutBuf += chunk.toString('utf8');
      const lines = senderStdoutBuf.split('\n');
      senderStdoutBuf = lines.pop();
      for (const line of lines) {
        if (line.startsWith('SHARE_URL=')) shareUrl = line.slice('SHARE_URL='.length).trim();
        if (line.startsWith('SESSION_ID=')) sessionId = line.slice('SESSION_ID='.length).trim();
        if (line.trim() === 'SENDER_COMPLETED=true') senderCompleted = true;
        if (shareUrl && sessionId) {
          clearTimeout(timer);
          resolve();
        }
      }
    });
    senderProc.once('exit', (code) => {
      if (!shareUrl || !sessionId) {
        clearTimeout(timer);
        reject(new Error(`Sender exited early code=${code} stderr=${senderStderr}`));
      }
    });
  });

  const senderExitPromise = new Promise((resolve) => {
    senderProc.once('exit', (code) => resolve(code));
  });

  await senderUrlPromise;
  console.log(`  Native Swift sender ready (sessionId prefix=${sessionId.slice(0, 6)}...)`);

  // 2. Start Headless Chrome with DevTools protocol
  const chromeProfileDir = path.join(tmpDir, 'chrome-profile');
  fs.mkdirSync(chromeProfileDir, { recursive: true });
  chromeProc = spawn(chromeBin, [
    '--headless=new',
    '--remote-debugging-port=0',
    `--user-data-dir=${chromeProfileDir}`,
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-gpu',
    '--disable-background-networking',
    'about:blank',
  ], { stdio: ['ignore', 'pipe', 'pipe'] });

  const cdpPort = await new Promise((resolve, reject) => {
    let errBuf = '';
    const timer = setTimeout(() => reject(new Error(`Chrome CDP port timeout: ${errBuf}`)), 15_000);
    chromeProc.stderr.on('data', (chunk) => {
      errBuf += chunk.toString('utf8');
      const m = errBuf.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)\//);
      if (m) {
        clearTimeout(timer);
        resolve(Number(m[1]));
      }
    });
    chromeProc.once('exit', (code) => {
      clearTimeout(timer);
      reject(new Error(`Chrome exited early code=${code}: ${errBuf}`));
    });
  });

  const targets = await httpGetJson(`http://127.0.0.1:${cdpPort}/json/list`);
  const pageTarget = targets.find((t) => t.type === 'page' && t.webSocketDebuggerUrl);
  assert.ok(pageTarget, 'No Chrome page target found');
  cdp = new CDPClient(pageTarget.webSocketDebuggerUrl);
  await cdp.call('Page.enable');
  await cdp.call('Runtime.enable');

  // 3. Navigate Chrome to the Native Swift sender's share URL
  await cdp.call('Page.navigate', { url: shareUrl });

  // Wait for share-app.js capability probe to complete
  const deadline = Date.now() + 45_000;
  let clickedDownload = false;
  let clickedFallback = false;
  let finalStatus = null;
  let lastLoggedState = '';

  while (Date.now() < deadline) {
    const snap = await cdp.eval(`(() => {
      const badge = document.getElementById('status-badge')?.textContent?.trim() || '';
      const tier = document.getElementById('tier-pill')?.textContent?.trim() || '';
      const alertTitle = document.getElementById('alert-title')?.textContent?.trim() || '';
      const alertMsg = document.getElementById('alert-message')?.textContent?.trim() || '';
      const progBytes = document.getElementById('progress-bytes')?.textContent?.trim() || '';
      const dlBtn = document.getElementById('btn-download-browser');
      const fbBtn = document.getElementById('btn-fallback-buffer');
      const saveBtn = document.getElementById('btn-save-again');
      return {
        ready: document.readyState,
        badge,
        tier,
        alertTitle,
        alertMsg,
        progBytes,
        dlVisible: dlBtn ? !dlBtn.classList.contains('is-hidden') && !dlBtn.disabled : false,
        fbVisible: fbBtn ? !fbBtn.classList.contains('is-hidden') && !fbBtn.disabled : false,
        saveVisible: saveBtn ? !saveBtn.classList.contains('is-hidden') : false,
        hashCleared: window.location.hash === '',
      };
    })()`);

    const stateKey = `${snap.badge}|${snap.progBytes}|${snap.alertTitle}|${snap.alertMsg}`;
    if (stateKey !== lastLoggedState) {
      lastLoggedState = stateKey;
      console.log(`  [Chrome] badge="${snap.badge}" progress="${snap.progBytes}" alert="${snap.alertTitle}" msg="${snap.alertMsg}"`);
    }

    if (!clickedDownload && snap.ready === 'complete' && snap.dlVisible && snap.tier && !snap.tier.includes('Проверка браузера')) {
      assert.equal(snap.hashCleared, true, 'share-app.js must clear #secret from location.hash');
      await cdp.eval(`document.getElementById('btn-download-browser').click()`);
      clickedDownload = true;
      console.log(`  Chrome clicked "Скачать в браузере" (tier="${snap.tier}")`);
    }

    if (clickedDownload && !clickedFallback && snap.fbVisible) {
      await cdp.eval(`document.getElementById('btn-fallback-buffer').click()`);
      clickedFallback = true;
      console.log('  Chrome clicked "Сохранить через буфер браузера" (OPFS)');
    }

    if (snap.badge.startsWith('Завершено') || snap.saveVisible) {
      finalStatus = snap;
      break;
    }
    if (snap.badge === 'Ошибка') {
      throw new Error(`Chrome receiver failed: ${snap.alertTitle} — ${snap.alertMsg}`);
    }
    await new Promise((r) => setTimeout(r, 200));
  }

  assert.ok(finalStatus, `Timed out waiting for Chrome receiver completion. senderStderr=${senderStderr}`);
  console.log(`  Chrome receiver completed: badge="${finalStatus.badge}"`);

  // 4. Read the file from Chrome OPFS and compute SHA-256 directly in browser!
  const opfsCheck = await cdp.eval(`(async () => {
    const root = await navigator.storage.getDirectory();
    const found = [];
    async function walk(dir, prefix) {
      for await (const [name, handle] of dir.entries()) {
        if (handle.kind === 'directory') {
          await walk(handle, prefix ? prefix + '/' + name : name);
        } else if (handle.kind === 'file') {
          const file = await handle.getFile();
          const buf = await file.arrayBuffer();
          const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', buf));
          const hex = Array.from(digest).map(b => b.toString(16).padStart(2, '0')).join('');
          found.push({ dir: prefix, file: name, size: file.size, sha256: hex });
        }
      }
    }
    await walk(root, '');
    return found;
  })()`);

  assert.ok(Array.isArray(opfsCheck) && opfsCheck.length >= 1, `Expected saved file in Chrome OPFS, got ${JSON.stringify(opfsCheck)}`);
  const saved = opfsCheck.find((f) => f.size === expectedSize);
  assert.ok(saved, `Expected 5 MiB file in OPFS, got ${JSON.stringify(opfsCheck)}`);
  assert.equal(saved.sha256, expectedSha256, 'OPFS SHA-256 mismatch vs original 5 MiB file!');
  console.log(`  PASS: Chrome OPFS file verified (size=${saved.size}, sha256=${saved.sha256})`);

  // 5. Verify Native Swift Sender received TRANSFER_COMPLETE_ACK and sent COMPLETE
  const senderExitCode = await Promise.race([
    senderExitPromise,
    new Promise((_, rej) => setTimeout(() => rej(new Error('Sender did not exit after completion')), 10_000)),
  ]);
  assert.equal(senderExitCode, 0, `Sender exited with code ${senderExitCode}, stderr=${senderStderr}`);
  assert.equal(senderCompleted, true, 'Sender must print SENDER_COMPLETED=true');
  console.log('  PASS: Native Swift sender confirmed TRANSFER_COMPLETE_ACK -> COMPLETE');

  // 6. Verify one-time link is burned on Server/signaling (second receiver gets SESSION_COMPLETED)
  const secondErr = await new Promise((resolve, reject) => {
    const ws = new WebSocket(`ws://127.0.0.1:${sigPort}/ws/v1/signal`);
    const timer = setTimeout(() => { ws.close(); reject(new Error('Second receiver WS timeout')); }, 5_000);
    ws.addEventListener('message', (ev) => {
      const msg = JSON.parse(String(ev.data));
      if (msg.type === 'CHALLENGE') {
        ws.send(JSON.stringify({ type: 'AUTH_RECEIVER', sessionId, mode: 'initial' }));
      } else if (msg.type === 'ERROR') {
        clearTimeout(timer);
        ws.close();
        resolve(msg);
      }
    });
    ws.addEventListener('error', (e) => {
      clearTimeout(timer);
      reject(new Error(`Second receiver WS error: ${e.message || 'unknown'}`));
    });
  });

  assert.equal(secondErr.code, 'SESSION_COMPLETED', `Expected SESSION_COMPLETED for burned link, got ${JSON.stringify(secondErr)}`);
  console.log('  PASS: One-time link burned (second receiver rejected with SESSION_COMPLETED)');
  console.log('\nИНТЕГРАЦИЯ STAGE 11C (Swift Native Sender -> Server/signaling -> Chrome Web Receiver) ПРОЙДЕНА');
} finally {
  if (cdp) cdp.close();
  if (chromeProc && chromeProc.exitCode === null) {
    chromeProc.kill('SIGTERM');
  }
  if (senderProc && senderProc.exitCode === null) {
    senderProc.kill('SIGTERM');
  }
  await signaling.stop();
}
MJS

node "$DRIVER_MJS" "$REPO_ROOT" "$SENDER_BIN" "$TEST_FILE" "$CHROME_BIN" "$TMP_DIR"
