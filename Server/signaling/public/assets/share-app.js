/**
 * DownDone Stage 11D Web Receiver Client (DownDone-P2P-v1).
 * Zero dependencies, strict CSP compliant (no inline script/style, no innerHTML).
 */

import { StreamingSHA256 } from './sha256-stream.js';
import { ZipStreamWriter } from './zip-stream.js';
import {
  DATA_CHANNEL_LABEL,
  INNER_CHUNK,
  INNER_CREDIT_UPDATE,
  INNER_ERROR_ABORT,
  INNER_FILE_COMPLETE,
  INNER_MANIFEST,
  INNER_RANGE_ACK,
  INNER_REQUEST_RANGE,
  INNER_TRANSFER_COMPLETE_ACK,
  MODE_INITIAL,
  MODE_RESUME,
  MSG_HELLO_RECEIVER,
  MSG_HELLO_SENDER,
  SessionCipher,
  computeAuthMessage,
  computeSignalingResumeProof,
  computeTranscriptHash,
  decodeChunkInner,
  decodeHello,
  decodeJsonInner,
  deriveHandshakeKeys,
  encodeHello,
  encodeJsonInner,
  extractDtlsFingerprint,
  generateEphemeralKeyPair,
  parseShareLink,
  randomBytes,
  validateManifest,
  verifyAuthMessage,
  zeroize,
} from './share-crypto.js';

const MAX_MEMORY_BYTES = 256 * 1024 * 1024; // 256 MiB
const CREDIT_WINDOW_BYTES = 4 * 1024 * 1024; // 4 MiB receiver credit window
const CREDIT_GRANT_THRESHOLD = 1024 * 1024; // Grant credit after every 1 MiB flushed
const P2P_CONNECT_TIMEOUT_MS = 25_000;
const ICE_DISCONNECT_GRACE_MS = 6_000;
const TAIL_HASH_LEN = 65_536;

const NAT_FAILURE_MESSAGE =
  'Не удалось установить прямое соединение между сетями (ограничение роутера или фаервола). Файлы не передаются через сервер.';

const HEX_64_RE = /^[0-9a-fA-F]{64}$/;
const STUN_URL_RE = /^stun:(?:[A-Za-z0-9.-]+|\[[0-9a-fA-F:]+\])(?::(\d{1,5}))?$/i;
const BIDI_AND_UNSAFE_NAME_RE = /[<>:"/\\|?*\x00-\x1f\x7f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g;

// ---------------------------------------------------------------------------
// 1. Immediately capture #secret into closure memory and clear location.hash
// ---------------------------------------------------------------------------
const initialPath = window.location.pathname;
const initialHash = window.location.hash;
if (initialHash) {
  try {
    window.history.replaceState(null, '', initialPath);
  } catch {
    // Ignore history API restrictions
  }
}

let linkCreds = null;
let linkError = null;
try {
  linkCreds = parseShareLink(initialPath, initialHash);
} catch (err) {
  linkError = err instanceof Error ? err.message : 'INVALID_LINK';
}

// ---------------------------------------------------------------------------
// 2. DOM References
// ---------------------------------------------------------------------------
const el = {
  statusBadge: document.getElementById('status-badge'),
  tierPill: document.getElementById('tier-pill'),
  headline: document.getElementById('headline'),
  subtext: document.getElementById('subtext'),
  fileSummary: document.getElementById('file-summary'),
  fileName: document.getElementById('file-name'),
  fileDetails: document.getElementById('file-details'),
  progressPanel: document.getElementById('progress-panel'),
  progressLabel: document.getElementById('progress-label'),
  progressPercent: document.getElementById('progress-percent'),
  progressBar: document.getElementById('progress-bar'),
  progressBytes: document.getElementById('progress-bytes'),
  progressSpeed: document.getElementById('progress-speed'),
  alertBox: document.getElementById('alert-box'),
  alertTitle: document.getElementById('alert-title'),
  alertMessage: document.getElementById('alert-message'),
  btnDownloadBrowser: document.getElementById('btn-download-browser'),
  btnPickSave: document.getElementById('btn-pick-save'),
  btnSaveAgain: document.getElementById('btn-save-again'),
  btnResume: document.getElementById('btn-resume'),
  btnFallbackBuffer: document.getElementById('btn-fallback-buffer'),
  btnOpenApp: document.getElementById('btn-open-app'),
  btnCopyLink: document.getElementById('btn-copy-link'),
  btnCancel: document.getElementById('btn-cancel'),
  appPromo: document.getElementById('app-promo'),
  btnGetApp: document.getElementById('btn-get-app'),
};

// ---------------------------------------------------------------------------
// 3. Formatting & UI Helpers (textContent & classList only — zero innerHTML)
// ---------------------------------------------------------------------------
function formatBytes(bytes) {
  if (!Number.isFinite(bytes) || bytes < 0) return '0 Б';
  if (bytes < 1024) return `${bytes} Б`;
  const units = ['КБ', 'МБ', 'ГБ', 'ТБ'];
  let val = bytes / 1024;
  let idx = 0;
  while (val >= 1024 && idx < units.length - 1) {
    val /= 1024;
    idx += 1;
  }
  return `${val.toFixed(val >= 100 ? 0 : val >= 10 ? 1 : 2)} ${units[idx]}`;
}

function formatFilesCount(count) {
  const mod100 = count % 100;
  const mod10 = count % 10;
  if (mod100 >= 11 && mod100 <= 14) return `${count} файлов`;
  if (mod10 === 1) return `${count} файл`;
  if (mod10 >= 2 && mod10 <= 4) return `${count} файла`;
  return `${count} файлов`;
}

function setBadge(text, kind = 'neutral') {
  el.statusBadge.textContent = text;
  el.statusBadge.className = `badge badge-${kind}`;
}

function showAlert(kind, title, message) {
  el.alertBox.className = `alert-box is-${kind}`;
  el.alertTitle.textContent = title;
  el.alertMessage.textContent = message;
}

function hideAlert() {
  el.alertBox.className = 'alert-box is-hidden';
  el.alertTitle.textContent = '';
  el.alertMessage.textContent = '';
}

function setHidden(node, hidden) {
  if (!node) return;
  if (hidden) {
    node.classList.add('is-hidden');
  } else {
    node.classList.remove('is-hidden');
  }
}

function highlightDownDoneCTA(highlight) {
  if (highlight) {
    el.btnOpenApp.classList.add('btn-highlight');
    el.btnOpenApp.classList.remove('btn-secondary');
    el.appPromo.classList.add('is-highlighted');
    el.btnGetApp.classList.add('btn-highlight');
    el.btnGetApp.classList.remove('btn-secondary');
  } else {
    el.btnOpenApp.classList.remove('btn-highlight');
    el.btnOpenApp.classList.add('btn-secondary');
    el.appPromo.classList.remove('is-highlighted');
    el.btnGetApp.classList.remove('btn-highlight');
    el.btnGetApp.classList.add('btn-secondary');
  }
}

function sanitizeSuggestedFileName(name, isMultiFile) {
  let clean = String(name || '').replace(BIDI_AND_UNSAFE_NAME_RE, '_').trim();
  if (!clean || clean === '.' || clean === '..') {
    clean = 'download';
  }
  if (isMultiFile) {
    return clean.toLowerCase().endsWith('.zip') ? clean : `${clean}.zip`;
  }
  return clean;
}

function isValidStunUrl(rawUrl) {
  if (typeof rawUrl !== 'string') return false;
  const trimmed = rawUrl.trim();
  const match = STUN_URL_RE.exec(trimmed);
  if (!match) return false;
  if (match[1] !== undefined) {
    const port = Number.parseInt(match[1], 10);
    if (!Number.isInteger(port) || port < 1 || port > 65535) {
      return false;
    }
  }
  return true;
}

function sanitizeIceServers(rawList) {
  if (!Array.isArray(rawList)) return [];
  const safe = [];
  for (const item of rawList) {
    if (!item || typeof item !== 'object') continue;
    const urls = Array.isArray(item.urls) ? item.urls : typeof item.urls === 'string' ? [item.urls] : [];
    const validUrls = urls.filter((u) => isValidStunUrl(u)).map((u) => u.trim());
    if (validUrls.length > 0) {
      safe.push({ urls: validUrls.length === 1 ? validUrls[0] : validUrls });
    }
  }
  return safe;
}

function mapSignalingError(code) {
  switch (code) {
    case 'SENDER_OFFLINE':
      return 'Отправитель сейчас не в сети. Попросите открыть DownDone и оставить передачу активной.';
    case 'SESSION_NOT_FOUND':
      return 'Ссылка не найдена или срок её действия истёк.';
    case 'SESSION_EXPIRED':
      return 'Срок действия одноразовой ссылки истёк.';
    case 'SESSION_COMPLETED':
      return 'Передача по этой одноразовой ссылке уже завершена.';
    case 'SESSION_REVOKED':
      return 'Отправитель отменил эту ссылку.';
    case 'SESSION_ALREADY_CLAIMED':
      return 'Эта одноразовая ссылка уже занята другим получателем.';
    case 'SESSION_BUSY':
      return 'К этой ссылке уже подключён другой получатель.';
    case 'AUTH_REJECTED':
      return 'Ключ шифрования в ссылке не подошёл. Проверьте, что ссылка скопирована полностью.';
    case 'RATE_LIMITED':
      return 'Слишком много попыток подключения. Подождите немного и повторите.';
    default:
      return `Ошибка сервера сигналинга (${code || 'UNKNOWN'}).`;
  }
}

// ---------------------------------------------------------------------------
// 4. Browser Capabilities & Pre-flight Storage Probe
// ---------------------------------------------------------------------------
const capabilities = {
  hasFSA: typeof window.showSaveFilePicker === 'function',
  hasWorker: typeof Worker === 'function',
  hasOPFS: false,
  quotaBytes: null,
  usageBytes: null,
  availableBytes: null,
  probed: false,
};

async function refreshStorageEstimate() {
  if (navigator.storage && typeof navigator.storage.estimate === 'function') {
    try {
      const est = await navigator.storage.estimate();
      if (typeof est.quota === 'number' && Number.isFinite(est.quota)) {
        capabilities.quotaBytes = est.quota;
      }
      if (typeof est.usage === 'number' && Number.isFinite(est.usage)) {
        capabilities.usageBytes = est.usage;
      }
      if (capabilities.quotaBytes !== null && capabilities.usageBytes !== null) {
        capabilities.availableBytes = Math.max(0, capabilities.quotaBytes - capabilities.usageBytes);
      }
    } catch {
      // Ignore storage estimate failure
    }
  }
}

function createWorkerClient() {
  const worker = new Worker('/assets/opfs-worker.js', { type: 'module' });
  let nextId = 1;
  const pending = new Map();

  worker.addEventListener('message', (ev) => {
    const { id, ok, result, error } = ev.data || {};
    const entry = pending.get(id);
    if (!entry) return;
    pending.delete(id);
    if (ok) {
      entry.resolve(result);
    } else {
      entry.reject(new Error(error || 'Worker error'));
    }
  });

  worker.addEventListener('error', (ev) => {
    const err = new Error(ev.message || 'Storage worker crashed');
    for (const entry of pending.values()) {
      entry.reject(err);
    }
    pending.clear();
  });

  return {
    call(cmd, payload = {}, transfer = []) {
      const id = nextId++;
      return new Promise((resolve, reject) => {
        pending.set(id, { resolve, reject });
        worker.postMessage({ id, cmd, payload }, transfer);
      });
    },
    terminate() {
      for (const entry of pending.values()) {
        entry.reject(new Error('Worker terminated'));
      }
      pending.clear();
      worker.terminate();
    },
  };
}

async function probeCapabilities() {
  await refreshStorageEstimate();
  if (capabilities.hasWorker && navigator.storage && typeof navigator.storage.getDirectory === 'function') {
    let probe = null;
    try {
      probe = createWorkerClient();
      const res = await probe.call('init', { preferredMode: 'opfs' });
      capabilities.hasOPFS = res.mode === 'opfs';
      await probe.call('cleanup');
    } catch {
      capabilities.hasOPFS = false;
    } finally {
      if (probe) probe.terminate();
    }
  }
  capabilities.probed = true;

  if (capabilities.hasFSA) {
    el.tierPill.textContent = 'Прямое сохранение на диск';
  } else if (capabilities.hasOPFS) {
    const availStr =
      capabilities.availableBytes !== null ? ` (до ${formatBytes(capabilities.availableBytes)})` : '';
    el.tierPill.textContent = `Сохранение через браузер${availStr}`;
  } else {
    el.tierPill.textContent = 'Память браузера (до 256 МБ)';
  }
}

// ---------------------------------------------------------------------------
// 5. Strict Linear Transfer State Machine
// ---------------------------------------------------------------------------
// States: 'IDLE' | 'WAIT_HELLO' | 'WAIT_AUTH' | 'WAIT_MANIFEST' | 'WAIT_RANGE_ACK' | 'RECEIVING' | 'INTERRUPTED' | 'DONE' | 'FAILED'
let state = 'IDLE';
// Signaling one-shot state: 'IDLE' | 'WAIT_CHALLENGE' | 'WAIT_AUTH_OK' | 'WAIT_OFFER' | 'ACTIVE'
let signalState = 'IDLE';
let currentMode = MODE_INITIAL;
let storageTier = null; // 'fsa' | 'opfs' | 'memory'

let ws = null;
let pc = null;
let dc = null;
let dcQueue = Promise.resolve();
let sendQueue = Promise.resolve();
let pendingIceCandidates = [];
let connectTimer = null;
let iceDisconnectTimer = null;

// Crypto & handshake state
let localFp = null;
let remoteFp = null;
let ephemeralKeys = null;
let nonceR = null;
let transcriptHash = null;
let authKey = null;
let cipher = null;
let resumeTokenBytes = null;

// Manifest & transfer progress state
let manifest = null;
let waitingForUserStorageChoice = false;
let pickerInFlight = false;
let currentFileIndex = 0;
let expectedFileOffset = 0;
let requestedOffset = 0;
let totalReceivedBytes = 0;
let outstandingCredit = 0;
let ungrantedFlushedBytes = 0;
let verifiedFiles = [];
let transferStartTime = 0;
let lastProgressRenderMs = 0;

// Storage handles
let workerClient = null;
let fsaWritable = null;
let fsaZipWriter = null;
let fsaFileHasher = null;

// Local completed file reference (kept alive until tab closes for "Сохранить файл ещё раз")
let savedLocalOutput = null; // { kind: 'opfs', dirName, fileName, downloadName } | { kind: 'blob', blob, downloadName }

function clearTimers() {
  if (connectTimer !== null) {
    clearTimeout(connectTimer);
    connectTimer = null;
  }
  if (iceDisconnectTimer !== null) {
    clearTimeout(iceDisconnectTimer);
    iceDisconnectTimer = null;
  }
}

function closeTransportOnly() {
  clearTimers();
  if (dc) {
    dc.onmessage = null;
    dc.onopen = null;
    dc.onclose = null;
    dc.onerror = null;
    try {
      dc.close();
    } catch {
      // ignore
    }
    dc = null;
  }
  if (pc) {
    pc.onicecandidate = null;
    pc.ondatachannel = null;
    pc.oniceconnectionstatechange = null;
    pc.onconnectionstatechange = null;
    try {
      pc.close();
    } catch {
      // ignore
    }
    pc = null;
  }
  if (ws) {
    ws.onopen = null;
    ws.onmessage = null;
    ws.onclose = null;
    ws.onerror = null;
    try {
      ws.close();
    } catch {
      // ignore
    }
    ws = null;
  }
  pendingIceCandidates = [];
  ephemeralKeys = null;
  if (nonceR) {
    zeroize(nonceR);
    nonceR = null;
  }
  transcriptHash = null;
  authKey = null;
  cipher = null;
  signalState = 'IDLE';
  sendQueue = Promise.resolve();
}

function abortFsaWritable() {
  if (fsaWritable) {
    const w = fsaWritable;
    fsaWritable = null;
    fsaZipWriter = null;
    fsaFileHasher = null;
    w.abort().catch(() => {});
  }
}

function sendEncrypted(innerBytes) {
  const run = sendQueue.then(async () => {
    if (!cipher || !dc || dc.readyState !== 'open') {
      throw new Error('Encrypted DataChannel is not open');
    }
    const frame = await cipher.encrypt(innerBytes);
    if (!dc || dc.readyState !== 'open') {
      throw new Error('DataChannel closed before send');
    }
    dc.send(frame);
  });
  sendQueue = run.catch(() => {});
  return run;
}

function enterInterrupted(userMessage) {
  if (state === 'FAILED' || state === 'DONE') return;
  state = 'INTERRUPTED';
  waitingForUserStorageChoice = false;
  pickerInFlight = false;
  closeTransportOnly();

  setBadge('Передача прервана', 'warn');
  el.headline.textContent = 'Соединение прервано';
  el.subtext.textContent = 'Прогресс сохранён в буфере браузера. Вы можете возобновить передачу.';
  showAlert('warn', 'Можно продолжить', userMessage);

  setHidden(el.btnDownloadBrowser, true);
  setHidden(el.btnPickSave, true);
  setHidden(el.btnFallbackBuffer, true);
  setHidden(el.btnSaveAgain, true);
  setHidden(el.btnCancel, false);
  setHidden(el.btnResume, false);
  highlightDownDoneCTA(false);
}

function canResumeTransfer() {
  return (
    Boolean(resumeTokenBytes) &&
    Boolean(manifest) &&
    (storageTier === 'opfs' || storageTier === 'memory') &&
    workerClient !== null &&
    (state === 'RECEIVING' || state === 'WAIT_RANGE_ACK' || currentMode === MODE_RESUME)
  );
}

function cleanupAndTerminateWorker() {
  if (!workerClient) return;
  const wc = workerClient;
  workerClient = null;
  wc.call('cleanup')
    .catch(() => {})
    .finally(() => {
      wc.terminate();
    });
}

function fail(code, userMessage) {
  if (state === 'FAILED' || state === 'DONE') return;
  state = 'FAILED';
  waitingForUserStorageChoice = false;
  pickerInFlight = false;

  closeTransportOnly();
  abortFsaWritable();
  cleanupAndTerminateWorker();

  if (resumeTokenBytes) {
    zeroize(resumeTokenBytes);
    resumeTokenBytes = null;
  }

  setBadge('Ошибка', 'error');
  el.headline.textContent = 'Не удалось получить файл';
  el.subtext.textContent = 'Прямая передача остановлена.';
  showAlert('error', 'Передача прервана', userMessage);

  setHidden(el.btnDownloadBrowser, true);
  setHidden(el.btnPickSave, true);
  setHidden(el.btnFallbackBuffer, true);
  setHidden(el.btnSaveAgain, true);
  setHidden(el.btnCancel, true);
  setHidden(el.btnResume, true);
  highlightDownDoneCTA(true);
}

async function abortAndFail(code, userMessage) {
  if (state === 'FAILED' || state === 'DONE') return;
  if (cipher && dc && dc.readyState === 'open') {
    try {
      await sendEncrypted(
        encodeJsonInner(INNER_ERROR_ABORT, { code, message: String(userMessage).slice(0, 200) }),
      );
    } catch {
      // Best-effort abort notification
    }
  }
  fail(code, userMessage);
}

function updateProgressUI(force = false) {
  if (!manifest) return;
  const now = performance.now();
  if (!force && now - lastProgressRenderMs < 100) return;
  lastProgressRenderMs = now;

  const total = manifest.totalSize;
  const received = Math.min(totalReceivedBytes, total);
  // Handle 0-byte files cleanly without NaN%
  const pct = total === 0 ? 100 : Math.min(100, Math.floor((received / total) * 100));

  el.progressBar.max = 100;
  el.progressBar.value = pct;
  el.progressPercent.textContent = `${pct}%`;
  el.progressBytes.textContent = `${formatBytes(received)} / ${formatBytes(total)}`;

  const activeFile = manifest.files[currentFileIndex];
  if (activeFile) {
    el.progressLabel.textContent = manifest.isMultiFile
      ? `Файл ${currentFileIndex + 1} из ${manifest.files.length}: ${activeFile.relPath}`
      : activeFile.relPath;
  }

  if (transferStartTime > 0 && received > 0) {
    const elapsedSec = Math.max(0.1, (now - transferStartTime) / 1000);
    const speed = received / elapsedSec;
    el.progressSpeed.textContent = `${formatBytes(speed)}/с`;
  } else {
    el.progressSpeed.textContent = '';
  }
}

async function triggerBrowserDownload(blobOrFile, filename) {
  const url = URL.createObjectURL(blobOrFile);
  try {
    const a = document.createElement('a');
    a.href = url;
    a.download = filename;
    document.body.appendChild(a);
    a.click();
    a.remove();
  } finally {
    setTimeout(() => URL.revokeObjectURL(url), 60_000);
  }
}

async function saveFromLocalOutput() {
  if (!savedLocalOutput) return;
  if (savedLocalOutput.kind === 'opfs') {
    const root = await navigator.storage.getDirectory();
    const dir = await root.getDirectoryHandle(savedLocalOutput.dirName);
    const fileHandle = await dir.getFileHandle(savedLocalOutput.fileName);
    const file = await fileHandle.getFile();
    await triggerBrowserDownload(file, savedLocalOutput.downloadName);
  } else if (savedLocalOutput.kind === 'blob') {
    await triggerBrowserDownload(savedLocalOutput.blob, savedLocalOutput.downloadName);
  }
}

// ---------------------------------------------------------------------------
// 6. Transfer Protocol Flow
// ---------------------------------------------------------------------------
async function requestCurrentFile() {
  if (state === 'FAILED' || state === 'DONE' || !manifest) return;
  const file = manifest.files[currentFileIndex];
  if (!file) {
    fail('INTERNAL_ERROR', 'Внутренняя ошибка индекса файла.');
    return;
  }

  state = 'WAIT_RANGE_ACK';
  requestedOffset = expectedFileOffset;
  outstandingCredit = CREDIT_WINDOW_BYTES;
  ungrantedFlushedBytes = 0;

  let tailHash = null;
  if (requestedOffset > 0 && workerClient) {
    const res = await workerClient.call('computeTailHash', {
      fileId: file.id,
      offset: requestedOffset,
      tailLength: TAIL_HASH_LEN,
    });
    requestedOffset = res.offset;
    expectedFileOffset = res.offset;
    tailHash = res.tailHash;
  }

  const reqPayload = {
    fileId: file.id,
    offset: requestedOffset,
    creditBytes: CREDIT_WINDOW_BYTES,
  };
  if (tailHash) {
    reqPayload.tailHash = tailHash;
  }

  await sendEncrypted(encodeJsonInner(INNER_REQUEST_RANGE, reqPayload));
}

async function startWithWorkerTier(preferredMode) {
  if (!manifest || state === 'FAILED' || state === 'DONE') return;
  waitingForUserStorageChoice = false;
  setHidden(el.btnPickSave, true);
  setHidden(el.btnFallbackBuffer, true);
  setHidden(el.progressPanel, false);
  setHidden(el.btnCancel, false);
  hideAlert();

  if (!workerClient) {
    workerClient = createWorkerClient();
    const initRes = await workerClient.call('init', { preferredMode });
    storageTier = initRes.mode; // 'opfs' | 'memory'
  }

  if (storageTier === 'memory' && manifest.totalSize > MAX_MEMORY_BYTES) {
    await abortAndFail(
      'MEMORY_LIMIT',
      `Размер передачи (${formatBytes(manifest.totalSize)}) превышает безопасный лимит памяти браузера (256 МБ). Откройте ссылку в DownDone.`,
    );
    return;
  }

  setBadge('Передача', 'active');
  el.headline.textContent = 'Идёт загрузка файла';
  el.subtext.textContent =
    storageTier === 'opfs'
      ? 'Потоковое сохранение в защищённое хранилище браузера (OPFS) с проверкой SHA-256.'
      : 'Сохранение в памяти браузера с проверкой SHA-256.';

  if (transferStartTime === 0) {
    transferStartTime = performance.now();
  }
  updateProgressUI(true);
  await requestCurrentFile();
}

async function stopDueToStorageLimit(badgeText, headlineText, subtextText, alertTitle, alertMessage) {
  waitingForUserStorageChoice = false;
  pickerInFlight = false;
  state = 'FAILED';

  if (cipher && dc && dc.readyState === 'open') {
    try {
      await sendEncrypted(
        encodeJsonInner(INNER_ERROR_ABORT, { code: 'STORAGE_LIMIT', message: alertTitle }),
      );
    } catch {
      // Best-effort abort notification
    }
  }

  closeTransportOnly();
  abortFsaWritable();
  cleanupAndTerminateWorker();

  if (resumeTokenBytes) {
    zeroize(resumeTokenBytes);
    resumeTokenBytes = null;
  }

  setBadge(badgeText, 'warn');
  el.headline.textContent = headlineText;
  el.subtext.textContent = subtextText;
  showAlert('warn', alertTitle, alertMessage);

  setHidden(el.btnDownloadBrowser, true);
  setHidden(el.btnPickSave, true);
  setHidden(el.btnFallbackBuffer, true);
  setHidden(el.btnCancel, true);
  setHidden(el.btnResume, true);
  highlightDownDoneCTA(true);
}

async function checkWorkerStorageQuota(targetMode) {
  await refreshStorageEstimate();
  if (targetMode === 'opfs') {
    const required = manifest.isMultiFile ? manifest.totalSize * 2 : manifest.totalSize;
    const headroom = 16 * 1024 * 1024;
    if (
      capabilities.quotaBytes !== null &&
      capabilities.quotaBytes > 0 &&
      capabilities.availableBytes !== null &&
      required + headroom > capabilities.availableBytes
    ) {
      await stopDueToStorageLimit(
        'Недостаточно места',
        'Файл слишком большой для буфера браузера',
        'Загрузка остановлена до начала передачи, чтобы не переполнить хранилище браузера.',
        'Ограничение квоты браузера',
        `Требуется около ${formatBytes(required)}, а в хранилище браузера доступно ${formatBytes(capabilities.availableBytes)}. Откройте эту ссылку в приложении DownDone для сохранения напрямую на диск.`,
      );
      return false;
    }
    return true;
  }

  if (manifest.totalSize > MAX_MEMORY_BYTES) {
    await stopDueToStorageLimit(
      'Ограничение браузера',
      'Файл превышает лимит браузера (256 МБ)',
      'Этот браузер не поддерживает потоковое сохранение на диск или OPFS. Чтобы скачать файл без ограничений, используйте DownDone.',
      'Рекомендуется открыть в DownDone',
      `Размер передачи: ${formatBytes(manifest.totalSize)}. Загрузка в оперативную память браузера ограничена 256 МБ и не была запущена.`,
    );
    return false;
  }
  return true;
}

async function startWithFsaPicker() {
  if (!manifest || !waitingForUserStorageChoice || pickerInFlight || state === 'FAILED' || state === 'DONE') {
    return;
  }
  pickerInFlight = true;
  el.btnPickSave.disabled = true;
  el.btnFallbackBuffer.disabled = true;

  const suggestedName = sanitizeSuggestedFileName(manifest.shareName, manifest.isMultiFile);

  let handle;
  try {
    handle = await window.showSaveFilePicker({ suggestedName });
  } catch (err) {
    pickerInFlight = false;
    el.btnPickSave.disabled = false;
    el.btnFallbackBuffer.disabled = false;
    if (err && err.name === 'AbortError') {
      // User cancelled picker — stay ready so they can try again or choose buffer fallback
      return;
    }
    fail('FSA_ERROR', `Не удалось открыть диалог сохранения: ${err?.message || err}`);
    return;
  }

  try {
    fsaWritable = await handle.createWritable();
  } catch (err) {
    pickerInFlight = false;
    el.btnPickSave.disabled = false;
    el.btnFallbackBuffer.disabled = false;
    fail('FSA_ERROR', `Не удалось открыть файл для записи: ${err?.message || err}`);
    return;
  }

  pickerInFlight = false;
  el.btnPickSave.disabled = false;
  el.btnFallbackBuffer.disabled = false;
  storageTier = 'fsa';
  waitingForUserStorageChoice = false;
  if (manifest.isMultiFile) {
    fsaZipWriter = new ZipStreamWriter(async (chunk) => {
      if (!fsaWritable) throw new Error('Writable closed');
      await fsaWritable.write(chunk);
    });
  }

  setHidden(el.btnPickSave, true);
  setHidden(el.btnFallbackBuffer, true);
  setHidden(el.progressPanel, false);
  setHidden(el.btnCancel, false);
  hideAlert();

  setBadge('Передача на диск', 'active');
  el.headline.textContent = 'Идёт прямая запись на диск';
  el.subtext.textContent = 'Данные расшифровываются и записываются напрямую в выбранный файл с проверкой SHA-256.';

  transferStartTime = performance.now();
  updateProgressUI(true);
  await requestCurrentFile();
}

async function evaluateStorageBeforeDownload() {
  await refreshStorageEstimate();

  el.fileName.textContent = manifest.shareName;
  el.fileDetails.textContent = manifest.isMultiFile
    ? `${formatBytes(manifest.totalSize)} · ${formatFilesCount(manifest.files.length)} (будет сохранён ZIP)`
    : `${formatBytes(manifest.totalSize)} · 1 файл`;
  setHidden(el.fileSummary, false);

  // Resume mode reuses the existing OPFS/memory worker directly
  if (currentMode === MODE_RESUME && workerClient) {
    await startWithWorkerTier(storageTier || 'opfs');
    return;
  }

  // Tier 1: File System Access API (showSaveFilePicker)
  if (capabilities.hasFSA) {
    waitingForUserStorageChoice = true;
    setBadge('Готово к сохранению', 'active');
    el.headline.textContent = 'Выберите, куда сохранить файл';
    el.subtext.textContent =
      'Соединение установлено и зашифровано. Нажмите кнопку ниже, чтобы выбрать папку на диске.';
    setHidden(el.btnDownloadBrowser, true);
    setHidden(el.btnPickSave, false);
    // Offer buffer fallback if OPFS works or file fits in 256 MiB memory cap
    const canFallback = capabilities.hasOPFS || manifest.totalSize <= MAX_MEMORY_BYTES;
    setHidden(el.btnFallbackBuffer, !canFallback);
    setHidden(el.btnCancel, false);
    return;
  }

  // Tier 2: OPFS Worker available (Safari / Firefox)
  if (capabilities.hasOPFS) {
    if (!(await checkWorkerStorageQuota('opfs'))) {
      return;
    }
    await startWithWorkerTier('opfs');
    return;
  }

  // Tier 3: Memory fallback only (hard cap 256 MiB)
  if (!(await checkWorkerStorageQuota('memory'))) {
    return;
  }
  await startWithWorkerTier('memory');
}

async function handleRangeAck(payload) {
  const file = manifest.files[currentFileIndex];
  if (payload.fileId !== file.id) {
    await abortAndFail('PROTOCOL_ERROR', 'Несовпадение fileId в RANGE_ACK.');
    return;
  }
  if (!payload.ok) {
    fail('RANGE_REJECTED', payload.reason || 'Отправитель отклонил запрос файла.');
    return;
  }
  if (
    !Number.isSafeInteger(payload.acceptedOffset) ||
    payload.acceptedOffset < 0 ||
    payload.acceptedOffset > requestedOffset ||
    payload.acceptedOffset > file.size
  ) {
    await abortAndFail('PROTOCOL_ERROR', 'Некорректное смещение acceptedOffset в RANGE_ACK.');
    return;
  }
  if (!Number.isInteger(payload.chunkSize) || payload.chunkSize <= 0 || payload.chunkSize > 4 * 1024 * 1024) {
    await abortAndFail('PROTOCOL_ERROR', 'Некорректный размер чанка в RANGE_ACK.');
    return;
  }

  // Handle rollback if sender rejected tailHash
  if (payload.acceptedOffset < expectedFileOffset) {
    const rolledBack = expectedFileOffset - payload.acceptedOffset;
    totalReceivedBytes = Math.max(0, totalReceivedBytes - rolledBack);
    expectedFileOffset = payload.acceptedOffset;
  }

  if (storageTier === 'fsa') {
    fsaFileHasher = new StreamingSHA256();
    if (manifest.isMultiFile && fsaZipWriter) {
      await fsaZipWriter.beginFile(file.relPath, { size: file.size });
    }
  } else if (workerClient) {
    await workerClient.call('openFile', { fileId: file.id, truncateTo: payload.acceptedOffset });
  }

  state = 'RECEIVING';
  updateProgressUI(true);
}

async function handleChunk(pt) {
  const file = manifest.files[currentFileIndex];
  const chunk = decodeChunkInner(pt);

  if (chunk.length <= 0) {
    await abortAndFail('PROTOCOL_ERROR', 'Получен пустой фрагмент данных (0 байт).');
    return;
  }
  if (chunk.fileId !== file.id) {
    await abortAndFail('PROTOCOL_ERROR', 'Получен фрагмент с неверным fileId.');
    return;
  }
  if (chunk.offset !== expectedFileOffset) {
    await abortAndFail('PROTOCOL_ERROR', 'Нарушен порядок смещений при передаче файла.');
    return;
  }
  if (chunk.offset + chunk.length > file.size) {
    await abortAndFail('PROTOCOL_ERROR', 'Получено больше данных, чем указано в размере файла.');
    return;
  }
  if (chunk.length > outstandingCredit) {
    await abortAndFail('FLOW_CONTROL_VIOLATION', 'Отправитель превысил окно управления потоком.');
    return;
  }

  outstandingCredit -= chunk.length;

  if (storageTier === 'fsa') {
    fsaFileHasher.update(chunk.payload);
    if (manifest.isMultiFile && fsaZipWriter) {
      await fsaZipWriter.writeChunk(chunk.payload);
    } else if (fsaWritable) {
      await fsaWritable.write(chunk.payload);
    } else {
      throw new Error('FSA writable stream is unavailable');
    }
  } else if (workerClient) {
    const copy = chunk.payload.slice();
    await workerClient.call(
      'writeChunk',
      { fileId: file.id, offset: chunk.offset, buffer: copy.buffer },
      [copy.buffer],
    );
  } else {
    throw new Error('No active storage sink');
  }

  expectedFileOffset += chunk.length;
  totalReceivedBytes += chunk.length;
  ungrantedFlushedBytes += chunk.length;
  updateProgressUI(false);

  // Replenish credit AFTER bytes are safely flushed to disk/OPFS
  if (ungrantedFlushedBytes >= CREDIT_GRANT_THRESHOLD && expectedFileOffset < file.size) {
    const grantBytes = ungrantedFlushedBytes;
    ungrantedFlushedBytes = 0;
    outstandingCredit += grantBytes;
    await sendEncrypted(encodeJsonInner(INNER_CREDIT_UPDATE, { fileId: file.id, grantBytes }));
  }
}

async function handleFileComplete(payload) {
  const file = manifest.files[currentFileIndex];
  if (payload.fileId !== file.id) {
    await abortAndFail('PROTOCOL_ERROR', 'Несовпадение fileId в FILE_COMPLETE.');
    return;
  }
  if (payload.totalBytes !== file.size || expectedFileOffset !== file.size) {
    await abortAndFail('SIZE_MISMATCH', 'Размер полученного файла не совпадает с манифестом.');
    return;
  }
  if (typeof payload.sha256 !== 'string' || !HEX_64_RE.test(payload.sha256)) {
    await abortAndFail('PROTOCOL_ERROR', 'Некорректная контрольная сумма SHA-256 от отправителя.');
    return;
  }

  setBadge('Проверка SHA-256…', 'active');
  let computedHash;
  let singleOpfsResult = null;

  if (storageTier === 'fsa') {
    if (manifest.isMultiFile && fsaZipWriter) {
      await fsaZipWriter.endFile();
    }
    computedHash = fsaFileHasher.digestHex();
    fsaFileHasher = null;
  } else if (workerClient) {
    const res = await workerClient.call('finalizeAndHash', {
      fileId: file.id,
      expectedSize: file.size,
    });
    computedHash = res.sha256;
    singleOpfsResult = res;
  } else {
    throw new Error('No active storage sink');
  }

  if (computedHash !== payload.sha256.toLowerCase()) {
    await abortAndFail('SHA256_MISMATCH', `Контрольная сумма SHA-256 не совпала для файла «${file.relPath}».`);
    return;
  }

  verifiedFiles.push({
    fileId: file.id,
    size: file.size,
    sha256: computedHash,
  });

  currentFileIndex += 1;
  expectedFileOffset = 0;
  requestedOffset = 0;

  if (currentFileIndex < manifest.files.length) {
    setBadge('Передача', 'active');
    await requestCurrentFile();
    return;
  }

  // All files received and verified! Finalize storage BEFORE sending TRANSFER_COMPLETE_ACK.
  const downloadName = sanitizeSuggestedFileName(manifest.shareName, manifest.isMultiFile);
  let ackMode;

  if (storageTier === 'fsa') {
    if (manifest.isMultiFile && fsaZipWriter) {
      await fsaZipWriter.finalize();
      fsaZipWriter = null;
    }
    await fsaWritable.close();
    fsaWritable = null;
    ackMode = 'disk_saved';
  } else if (storageTier === 'opfs') {
    ackMode = 'opfs_verified';
    if (manifest.isMultiFile) {
      setBadge('Сборка ZIP…', 'active');
      const zipRes = await workerClient.call('buildZipArchive', {
        entries: manifest.files.map((f) => ({ fileId: f.id, relPath: f.relPath })),
      });
      savedLocalOutput = {
        kind: 'opfs',
        dirName: zipRes.opfsDirName,
        fileName: zipRes.opfsFileName,
        downloadName,
      };
    } else {
      savedLocalOutput = {
        kind: 'opfs',
        dirName: singleOpfsResult.opfsDirName,
        fileName: singleOpfsResult.opfsFileName,
        downloadName,
      };
    }
  } else {
    ackMode = 'opfs_verified';
    if (manifest.isMultiFile) {
      setBadge('Сборка ZIP…', 'active');
      const zipRes = await workerClient.call('buildZipArchive', {
        entries: manifest.files.map((f) => ({ fileId: f.id, relPath: f.relPath })),
      });
      savedLocalOutput = {
        kind: 'blob',
        blob: zipRes.blob,
        downloadName,
      };
    } else {
      const blobRes = await workerClient.call('getMemoryBlob', { fileId: manifest.files[0].id });
      savedLocalOutput = {
        kind: 'blob',
        blob: blobRes.blob,
        downloadName,
      };
    }
    // Immediately release Tier 3 memory worker now that final Blob is in main thread
    if (workerClient) {
      workerClient.terminate();
      workerClient = null;
    }
  }

  await sendEncrypted(
    encodeJsonInner(INNER_TRANSFER_COMPLETE_ACK, {
      mode: ackMode,
      verifiedFiles,
    }),
  );

  state = 'DONE';
  updateProgressUI(true);

  // Immediately zeroize link secret & disable one-time link buttons once completed
  if (linkCreds?.secretBytes) {
    zeroize(linkCreds.secretBytes);
  }
  linkCreds = null;
  el.btnOpenApp.disabled = true;
  el.btnCopyLink.disabled = true;

  // Allow ACK frame to flush briefly before closing transport
  setTimeout(() => {
    closeTransportOnly();
    if (resumeTokenBytes) {
      zeroize(resumeTokenBytes);
      resumeTokenBytes = null;
    }
  }, 250);

  setBadge('Завершено · SHA-256 OK', 'success');
  el.headline.textContent = 'Передача успешно завершена';
  el.subtext.textContent =
    ackMode === 'disk_saved'
      ? 'Файл проверен по SHA-256 и сохранён прямо на ваш диск.'
      : 'Файл проверен по SHA-256. Если загрузка в браузере не началась автоматически, нажмите «Сохранить файл ещё раз».';
  showAlert(
    'success',
    'Целостность подтверждена',
    manifest.isMultiFile
      ? `Проверено ${formatFilesCount(verifiedFiles.length)} (${formatBytes(manifest.totalSize)}).`
      : `SHA-256 совпал (${formatBytes(manifest.totalSize)}).`,
  );

  setHidden(el.btnDownloadBrowser, true);
  setHidden(el.btnPickSave, true);
  setHidden(el.btnFallbackBuffer, true);
  setHidden(el.btnResume, true);
  setHidden(el.btnCancel, true);

  if (savedLocalOutput) {
    setHidden(el.btnSaveAgain, false);
    try {
      await saveFromLocalOutput();
    } catch {
      // User can click "Сохранить файл ещё раз" if auto-download was blocked
    }
  }
}

async function processDataChannelMessage(rawData) {
  if (state === 'FAILED' || state === 'DONE') return;

  let bytes;
  if (rawData instanceof ArrayBuffer) {
    bytes = new Uint8Array(rawData);
  } else if (rawData instanceof Blob) {
    bytes = new Uint8Array(await rawData.arrayBuffer());
  } else {
    fail('PROTOCOL_ERROR', 'Получено небинарное сообщение в DataChannel.');
    return;
  }

  if (state === 'WAIT_HELLO') {
    const hello = decodeHello(bytes, MSG_HELLO_SENDER);
    if (hello.mode !== currentMode) {
      fail('PROTOCOL_ERROR', 'Режим рукопожатия отправителя не совпадает.');
      return;
    }
    transcriptHash = await computeTranscriptHash({
      sessionIdBytes: linkCreds.sessionIdBytes,
      mode: currentMode,
      fpSender: remoteFp,
      fpReceiver: localFp,
      pubSender: hello.publicKeyBytes,
      pubReceiver: ephemeralKeys.publicKeyBytes,
      nonceSender: hello.nonce,
      nonceReceiver: nonceR,
    });
    const derived = await deriveHandshakeKeys({
      mode: currentMode,
      sessionIdBytes: linkCreds.sessionIdBytes,
      secretBytes: linkCreds.secretBytes,
      resumeTokenBytes: currentMode === MODE_RESUME ? resumeTokenBytes : null,
      localPrivateKey: ephemeralKeys.privateKey,
      remotePublicKeyBytes: hello.publicKeyBytes,
      transcriptHash,
    });
    authKey = derived.authKey;
    cipher = new SessionCipher({
      sessionKey: derived.sessionKey,
      sessionIdBytes: linkCreds.sessionIdBytes,
      localRole: 'receiver',
      epoch: 0,
    });

    const authReceiverMsg = await computeAuthMessage(authKey, transcriptHash, 'receiver');
    if (state !== 'WAIT_HELLO' || !dc || dc.readyState !== 'open') return;
    dc.send(authReceiverMsg);
    state = 'WAIT_AUTH';
    return;
  }

  if (state === 'WAIT_AUTH') {
    const ok = await verifyAuthMessage(authKey, transcriptHash, 'sender', bytes);
    authKey = null;
    if (!ok) {
      fail('AUTH_FAILED', 'Ошибка проверки подлинности отправителя. Проверьте целостность ссылки.');
      return;
    }
    state = 'WAIT_MANIFEST';
    setBadge('Получение манифеста…', 'active');
    return;
  }

  if (!cipher) {
    fail('PROTOCOL_ERROR', 'Отсутствует ключ шифрования для расшифровки кадра.');
    return;
  }

  const pt = await cipher.decrypt(bytes);
  if (pt.byteLength < 1) {
    fail('PROTOCOL_ERROR', 'Пустое зашифрованное сообщение.');
    return;
  }

  const innerType = pt[0];
  if (innerType === INNER_ERROR_ABORT) {
    let reason = 'Отправитель прервал передачу.';
    try {
      const obj = decodeJsonInner(pt, INNER_ERROR_ABORT);
      if (typeof obj.message === 'string' && obj.message.length > 0) {
        reason = obj.message;
      }
    } catch {
      // ignore malformed abort JSON
    }
    fail('REMOTE_ABORT', reason);
    return;
  }

  if (state === 'WAIT_MANIFEST') {
    if (waitingForUserStorageChoice) {
      await abortAndFail('PROTOCOL_ERROR', 'Получено неожиданное сообщение (дубликат манифеста).');
      return;
    }
    if (innerType !== INNER_MANIFEST) {
      await abortAndFail('PROTOCOL_ERROR', 'Ожидалось сообщение MANIFEST.');
      return;
    }
    const rawManifest = decodeJsonInner(pt, INNER_MANIFEST);
    const validated = validateManifest(rawManifest, currentMode);
    if (currentMode === MODE_INITIAL) {
      manifest = validated;
      resumeTokenBytes = validated.resumeTokenBytes;
    } else {
      // Resume mode: enforce full manifest parity with original share
      const filesMatch =
        Boolean(manifest) &&
        validated.shareName === manifest.shareName &&
        validated.isMultiFile === manifest.isMultiFile &&
        validated.totalSize === manifest.totalSize &&
        validated.files.length === manifest.files.length &&
        validated.files.every(
          (f, i) =>
            f.id === manifest.files[i].id &&
            f.relPath === manifest.files[i].relPath &&
            f.size === manifest.files[i].size,
        );
      if (!filesMatch) {
        await abortAndFail('MANIFEST_MISMATCH', 'Манифест при возобновлении не совпадает с исходным.');
        return;
      }
    }
    await evaluateStorageBeforeDownload();
    return;
  }

  if (state === 'WAIT_RANGE_ACK') {
    if (innerType !== INNER_RANGE_ACK) {
      await abortAndFail('PROTOCOL_ERROR', 'Ожидалось сообщение RANGE_ACK.');
      return;
    }
    const ack = decodeJsonInner(pt, INNER_RANGE_ACK);
    await handleRangeAck(ack);
    return;
  }

  if (state === 'RECEIVING') {
    if (innerType === INNER_CHUNK) {
      await handleChunk(pt);
      return;
    }
    if (innerType === INNER_FILE_COMPLETE) {
      const completeObj = decodeJsonInner(pt, INNER_FILE_COMPLETE);
      await handleFileComplete(completeObj);
      return;
    }
    await abortAndFail('PROTOCOL_ERROR', `Неожиданный тип сообщения 0x${innerType.toString(16)} в состоянии RECEIVING.`);
    return;
  }

  fail('PROTOCOL_ERROR', `Сообщение в недопустимом состоянии ${state}.`);
}

async function onDataChannelOpen() {
  if (state !== 'WAIT_HELLO') return;
  clearTimers();
  setBadge('E2E-рукопожатие…', 'active');
  el.subtext.textContent = 'Проверка ключей шифрования и DTLS-отпечатков…';

  try {
    ephemeralKeys = await generateEphemeralKeyPair();
    nonceR = randomBytes(32);
    const helloReceiver = encodeHello({
      type: MSG_HELLO_RECEIVER,
      mode: currentMode,
      publicKeyBytes: ephemeralKeys.publicKeyBytes,
      nonce: nonceR,
    });
    if (state !== 'WAIT_HELLO' || !dc || dc.readyState !== 'open') return;
    dc.send(helloReceiver);
  } catch (err) {
    fail('HANDSHAKE_ERROR', err instanceof Error ? err.message : 'Ошибка криптографического рукопожатия.');
  }
}

function attachDataChannel(channel) {
  if (dc) {
    try {
      channel.close();
    } catch {
      // ignore
    }
    return;
  }
  dc = channel;
  dc.binaryType = 'arraybuffer';

  dc.onmessage = (event) => {
    dcQueue = dcQueue.then(() =>
      processDataChannelMessage(event.data).catch((err) => {
        void abortAndFail('PROTOCOL_ERROR', err instanceof Error ? err.message : 'Ошибка обработки данных.');
      }),
    );
  };

  dc.onclose = () => {
    if (state !== 'DONE' && state !== 'FAILED' && state !== 'INTERRUPTED') {
      const msg = 'Канал передачи данных закрыт до завершения загрузки.';
      if (canResumeTransfer()) {
        enterInterrupted(msg);
      } else {
        fail('CHANNEL_CLOSED', msg);
      }
    }
  };

  dc.onerror = () => {
    if (state !== 'DONE' && state !== 'FAILED' && state !== 'INTERRUPTED') {
      const msg = 'Ошибка канала передачи данных WebRTC.';
      if (canResumeTransfer()) {
        enterInterrupted(msg);
      } else {
        fail('CHANNEL_ERROR', msg);
      }
    }
  };

  // Guard against already-open incoming DataChannel
  if (dc.readyState === 'open') {
    void onDataChannelOpen();
  } else {
    dc.onopen = () => {
      void onDataChannelOpen();
    };
  }
}

function setupPeerConnection(iceServers) {
  pc = new RTCPeerConnection({ iceServers });

  pc.onicecandidate = (event) => {
    if (!event.candidate || !event.candidate.candidate || !ws || ws.readyState !== WebSocket.OPEN) {
      return;
    }
    ws.send(
      JSON.stringify({
        type: 'ICE_CANDIDATE',
        candidate: event.candidate.candidate,
        sdpMid: event.candidate.sdpMid ?? null,
        sdpMLineIndex: event.candidate.sdpMLineIndex ?? null,
      }),
    );
  };

  pc.ondatachannel = (event) => {
    const ch = event.channel;
    if (!ch || ch.label !== DATA_CHANNEL_LABEL) {
      try {
        ch?.close();
      } catch {
        // ignore
      }
      return;
    }
    attachDataChannel(ch);
  };

  pc.oniceconnectionstatechange = () => {
    if (!pc || state === 'DONE' || state === 'FAILED') return;
    const iceState = pc.iceConnectionState;
    if (iceState === 'connected' || iceState === 'completed') {
      if (iceDisconnectTimer !== null) {
        clearTimeout(iceDisconnectTimer);
        iceDisconnectTimer = null;
      }
      return;
    }
    if (iceState === 'failed') {
      if (canResumeTransfer()) {
        enterInterrupted(NAT_FAILURE_MESSAGE);
      } else {
        fail('ICE_FAILED', NAT_FAILURE_MESSAGE);
      }
      return;
    }
    if (iceState === 'disconnected' && iceDisconnectTimer === null) {
      iceDisconnectTimer = setTimeout(() => {
        iceDisconnectTimer = null;
        if (pc && (pc.iceConnectionState === 'disconnected' || pc.iceConnectionState === 'failed')) {
          if (canResumeTransfer()) {
            enterInterrupted(NAT_FAILURE_MESSAGE);
          } else {
            fail('ICE_DISCONNECTED', NAT_FAILURE_MESSAGE);
          }
        }
      }, ICE_DISCONNECT_GRACE_MS);
    }
  };

  pc.onconnectionstatechange = () => {
    if (!pc || state === 'DONE' || state === 'FAILED' || state === 'INTERRUPTED') return;
    if (pc.connectionState === 'failed') {
      if (canResumeTransfer()) {
        enterInterrupted(NAT_FAILURE_MESSAGE);
      } else {
        fail('PEER_FAILED', NAT_FAILURE_MESSAGE);
      }
    }
  };

  connectTimer = setTimeout(() => {
    connectTimer = null;
    if (state === 'WAIT_HELLO' && (!dc || dc.readyState !== 'open')) {
      if (canResumeTransfer()) {
        enterInterrupted(NAT_FAILURE_MESSAGE);
      } else {
        fail('ICE_TIMEOUT', NAT_FAILURE_MESSAGE);
      }
    }
  }, P2P_CONNECT_TIMEOUT_MS);
}

const TRANSIENT_RESUME_SIGNAL_CODES = new Set(['SENDER_OFFLINE', 'RATE_LIMITED', 'PEER_NOT_CONNECTED']);
const TERMINAL_REDIRECT_CODES = new Set([
  'SESSION_NOT_FOUND',
  'SESSION_EXPIRED',
  'SESSION_REVOKED',
  'SESSION_COMPLETED',
  'SESSION_ALREADY_CLAIMED',
]);

function cleanupAndRedirectHome() {
  state = 'FAILED';
  waitingForUserStorageChoice = false;
  pickerInFlight = false;
  closeTransportOnly();
  abortFsaWritable();
  cleanupAndTerminateWorker();
  if (linkCreds?.secretBytes) {
    zeroize(linkCreds.secretBytes);
  }
  if (resumeTokenBytes) {
    zeroize(resumeTokenBytes);
    resumeTokenBytes = null;
  }
  window.location.replace('/');
}

async function handleSignalingMessage(msg) {
  if (state === 'FAILED' || state === 'DONE' || state === 'INTERRUPTED') return;

  switch (msg.type) {
    case 'CHALLENGE': {
      if (signalState !== 'WAIT_CHALLENGE') {
        fail('SIGNAL_ERROR', 'Получено повторное или неожиданное сообщение CHALLENGE.');
        return;
      }
      if (typeof msg.nonce !== 'string' || msg.nonce.length === 0) {
        fail('SIGNAL_ERROR', 'Некорректный CHALLENGE от сервера сигналинга.');
        return;
      }
      signalState = 'WAIT_AUTH_OK';
      if (currentMode === MODE_RESUME) {
        const proof = await computeSignalingResumeProof(resumeTokenBytes, msg.nonce);
        if (!ws || ws.readyState !== WebSocket.OPEN) return;
        ws.send(
          JSON.stringify({
            type: 'AUTH_RECEIVER',
            sessionId: linkCreds.sessionId,
            mode: 'resume',
            proof,
          }),
        );
      } else {
        ws.send(
          JSON.stringify({
            type: 'AUTH_RECEIVER',
            sessionId: linkCreds.sessionId,
            mode: 'initial',
          }),
        );
      }
      break;
    }

    case 'AUTH_OK': {
      if (signalState !== 'WAIT_AUTH_OK') {
        fail('SIGNAL_ERROR', 'Получено повторное или неожиданное сообщение AUTH_OK.');
        return;
      }
      if (msg.role !== 'receiver') {
        fail('SIGNAL_ERROR', 'Некорректный ответ AUTH_OK от сервера.');
        return;
      }
      signalState = 'WAIT_OFFER';
      const safeIce = sanitizeIceServers(msg.iceServers);
      setBadge('Установка P2P…', 'active');
      el.subtext.textContent = 'Согласование прямого WebRTC-соединения с отправителем…';
      setupPeerConnection(safeIce);
      break;
    }

    case 'OFFER': {
      if (signalState !== 'WAIT_OFFER') {
        fail('SIGNAL_ERROR', 'Получено повторное или неожиданное сообщение OFFER.');
        return;
      }
      if (!pc || typeof msg.sdp !== 'string') {
        fail('SIGNAL_ERROR', 'Некорректное сообщение OFFER.');
        return;
      }
      signalState = 'ACTIVE';
      remoteFp = extractDtlsFingerprint(msg.sdp);
      await pc.setRemoteDescription({ type: 'offer', sdp: msg.sdp });

      const queued = pendingIceCandidates;
      pendingIceCandidates = [];
      for (const item of queued) {
        await pc.addIceCandidate(item);
      }

      const answer = await pc.createAnswer();
      await pc.setLocalDescription(answer);
      const localSdp = pc.localDescription?.sdp || answer.sdp;
      localFp = extractDtlsFingerprint(localSdp);

      if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: 'ANSWER', sdp: localSdp }));
      }
      break;
    }

    case 'ICE_CANDIDATE': {
      if (signalState !== 'WAIT_OFFER' && signalState !== 'ACTIVE') {
        fail('SIGNAL_ERROR', 'Получен ICE_CANDIDATE до завершения авторизации.');
        return;
      }
      const rawCand = typeof msg.candidate === 'string' ? msg.candidate : '';
      // Strip leading "a=" before addIceCandidate (Swift/libdatachannel compatibility)
      const cleaned = rawCand.startsWith('a=') ? rawCand.slice(2) : rawCand;
      const init = {
        candidate: cleaned,
        sdpMid: msg.sdpMid ?? null,
        sdpMLineIndex: msg.sdpMLineIndex ?? null,
      };
      if (!pc || !pc.remoteDescription) {
        pendingIceCandidates.push(init);
      } else {
        await pc.addIceCandidate(init);
      }
      break;
    }

    case 'BYE': {
      if (state !== 'DONE' && state !== 'FAILED' && state !== 'INTERRUPTED') {
        if (canResumeTransfer()) {
          enterInterrupted('Отправитель временно завершил соединение.');
        } else {
          fail('PEER_BYE', 'Отправитель завершил сессию.');
        }
      }
      break;
    }

    case 'PEER_DISCONNECTED': {
      if (state !== 'DONE' && state !== 'FAILED' && state !== 'INTERRUPTED' && (!dc || dc.readyState !== 'open')) {
        if (canResumeTransfer()) {
          enterInterrupted('Отправитель отключился. Попробуйте возобновить передачу.');
        } else {
          fail('SENDER_DISCONNECTED', 'Отправитель отключился до установления P2P-соединения.');
        }
      }
      break;
    }

    case 'SESSION_REVOKED':
      if (state !== 'DONE') {
        cleanupAndRedirectHome();
      }
      break;

    case 'SESSION_EXPIRED':
      if (state !== 'DONE') {
        cleanupAndRedirectHome();
      }
      break;

    case 'SESSION_COMPLETED':
      if (state !== 'DONE') {
        cleanupAndRedirectHome();
      }
      break;

    case 'ERROR': {
      if (TERMINAL_REDIRECT_CODES.has(msg.code)) {
        cleanupAndRedirectHome();
        break;
      }
      const errMsg = mapSignalingError(msg.code);
      if (canResumeTransfer() && TRANSIENT_RESUME_SIGNAL_CODES.has(msg.code)) {
        enterInterrupted(errMsg);
      } else {
        fail(msg.code || 'SIGNAL_ERROR', errMsg);
      }
      break;
    }

    default:
      break;
  }
}

function startSignalingConnection(mode) {
  if (!linkCreds) return;
  if (typeof RTCPeerConnection !== 'function' || !globalThis.crypto?.subtle) {
    fail(
      'UNSUPPORTED_BROWSER',
      'Ваш браузер не поддерживает WebRTC или WebCrypto (требуется HTTPS). Откройте ссылку в DownDone.',
    );
    return;
  }

  currentMode = mode;
  state = 'WAIT_HELLO';
  signalState = 'WAIT_CHALLENGE';
  dcQueue = Promise.resolve();
  sendQueue = Promise.resolve();
  localFp = null;
  remoteFp = null;
  pendingIceCandidates = [];
  hideAlert();
  highlightDownDoneCTA(false);

  setBadge(mode === MODE_RESUME ? 'Возобновление…' : 'Подключение…', 'active');
  el.headline.textContent = mode === MODE_RESUME ? 'Возобновление передачи' : 'Подключение к отправителю';
  el.subtext.textContent = 'Установка защищённого канала сигналинга…';

  setHidden(el.btnDownloadBrowser, true);
  setHidden(el.btnResume, true);
  setHidden(el.btnCancel, false);

  const wsProto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
  const wsUrl = `${wsProto}//${window.location.host}/ws/v1/signal`;
  const socket = new WebSocket(wsUrl);
  ws = socket;

  let wsQueue = Promise.resolve();

  socket.onmessage = (event) => {
    if (ws !== socket || typeof event.data !== 'string') return;
    wsQueue = wsQueue.then(() => {
      if (ws !== socket) return;
      let parsed;
      try {
        parsed = JSON.parse(event.data);
      } catch {
        fail('SIGNAL_ERROR', 'Получен некорректный JSON от сервера сигналинга.');
        return;
      }
      return handleSignalingMessage(parsed).catch((err) => {
        fail('SIGNAL_ERROR', err instanceof Error ? err.message : 'Ошибка сигналинга.');
      });
    });
  };

  socket.onerror = () => {
    wsQueue = wsQueue.then(() => {
      if (ws !== socket) return;
      if (state !== 'DONE' && state !== 'FAILED' && state !== 'INTERRUPTED' && (!dc || dc.readyState !== 'open')) {
        const msg = 'Не удалось подключиться к серверу сигналинга.';
        if (canResumeTransfer()) {
          enterInterrupted(msg);
        } else {
          fail('WS_ERROR', msg);
        }
      }
    });
  };

  socket.onclose = () => {
    wsQueue = wsQueue.then(() => {
      if (ws !== socket) return;
      if (state !== 'DONE' && state !== 'FAILED' && state !== 'INTERRUPTED' && (!dc || dc.readyState !== 'open')) {
        const msg = 'Соединение с сервером сигналинга закрыто до начала передачи.';
        if (canResumeTransfer()) {
          enterInterrupted(msg);
        } else {
          fail('WS_CLOSED', msg);
        }
      }
    });
  };
}

// ---------------------------------------------------------------------------
// 7. Button Handlers (secret never enters DOM attributes or inputs)
// ---------------------------------------------------------------------------
function buildDeepLink() {
  if (!linkCreds) return null;
  return `downdone://share?id=${linkCreds.sessionId}#${linkCreds.secretStr}`;
}

el.btnDownloadBrowser.addEventListener('click', () => {
  if (!linkCreds) return;
  startSignalingConnection(MODE_INITIAL);
});

el.btnPickSave.addEventListener('click', () => {
  void startWithFsaPicker();
});

el.btnFallbackBuffer.addEventListener('click', async () => {
  if (!waitingForUserStorageChoice || pickerInFlight || !manifest || state === 'FAILED' || state === 'DONE') {
    return;
  }
  pickerInFlight = true;
  el.btnPickSave.disabled = true;
  el.btnFallbackBuffer.disabled = true;
  try {
    const targetMode = capabilities.hasOPFS ? 'opfs' : 'memory';
    if (!(await checkWorkerStorageQuota(targetMode))) {
      return;
    }
    await startWithWorkerTier(targetMode);
  } finally {
    pickerInFlight = false;
    el.btnPickSave.disabled = false;
    el.btnFallbackBuffer.disabled = false;
  }
});

el.btnResume.addEventListener('click', () => {
  if (!linkCreds || !resumeTokenBytes) return;
  startSignalingConnection(MODE_RESUME);
});

el.btnSaveAgain.addEventListener('click', () => {
  saveFromLocalOutput().catch((err) => {
    showAlert('error', 'Не удалось сохранить повторно', err?.message || String(err));
  });
});

el.btnOpenApp.addEventListener('click', () => {
  const deepLink = buildDeepLink();
  if (!deepLink) return;
  window.location.href = deepLink;
});

el.btnCopyLink.addEventListener('click', async () => {
  const deepLink = buildDeepLink();
  if (!deepLink) return;
  try {
    await navigator.clipboard.writeText(deepLink);
    const prev = el.btnCopyLink.textContent;
    el.btnCopyLink.textContent = 'Ссылка скопирована';
    setTimeout(() => {
      el.btnCopyLink.textContent = prev;
    }, 2200);
  } catch {
    showAlert(
      'warn',
      'Доступ к буферу обмена запрещён',
      'Браузер заблокировал копирование. Нажмите «Открыть в DownDone» напрямую.',
    );
  }
});

el.btnCancel.addEventListener('click', () => {
  if (state === 'DONE' || state === 'FAILED') return;
  void abortAndFail('USER_CANCELLED', 'Передача отменена пользователем.');
});

window.addEventListener('pagehide', () => {
  closeTransportOnly();
  abortFsaWritable();
  if (workerClient) {
    workerClient.terminate();
    workerClient = null;
  }
  if (linkCreds?.secretBytes) {
    zeroize(linkCreds.secretBytes);
  }
  if (resumeTokenBytes) {
    zeroize(resumeTokenBytes);
    resumeTokenBytes = null;
  }
});

// ---------------------------------------------------------------------------
// 8. Initial Page Setup
// ---------------------------------------------------------------------------
if (linkError || !linkCreds) {
  cleanupAndRedirectHome();
} else {
  void probeCapabilities();
}
