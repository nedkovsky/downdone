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
  computeAuthMessage,
  computeSignalingInitialProof,
  computeSignalingResumeProof,
  computeTranscriptHash,
  decodeChunkInner,
  decodeHello,
  decodeJsonInner,
  decodeThumbnailDataInner,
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
  showcasePanel: document.getElementById('showcase-panel'),
  btnSelectAll: document.getElementById('btn-select-all'),
  btnDeselectAll: document.getElementById('btn-deselect-all'),
  selectionSummary: document.getElementById('selection-summary'),
  compatNote: document.getElementById('compat-note'),
  showcaseTree: document.getElementById('showcase-tree'),
  btnDownloadSelected: document.getElementById('btn-download-selected'),
  btnDownloadAll: document.getElementById('btn-download-all'),
  btnDownloadBuffer: document.getElementById('btn-download-buffer'),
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
// States: 'IDLE' | 'WAIT_HELLO' | 'WAIT_AUTH' | 'WAIT_MANIFEST' | 'SHOWCASE' | 'WAIT_SELECT_ACK' | 'WAIT_RANGE_ACK' | 'RECEIVING' | 'INTERRUPTED' | 'DONE' | 'FAILED'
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

// Manifest, showcase selection & transfer progress state
let manifest = null;
let selectedIds = new Set();
let activeFiles = [];
let activeTotalSize = 0;
let activeIsZip = false;
let activeDownloadName = 'download';
let folderCheckboxes = [];
let fileCheckboxes = new Map();
let thumbElements = new Map();
let thumbCache = new Map();
let thumbQueue = [];
let thumbInFlight = false;
let thumbObserver = null;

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
  stopThumbnailLoading();
  closeTransportOnly();

  setBadge('Передача прервана', 'warn');
  el.headline.textContent = 'Соединение прервано';
  el.subtext.textContent = 'Прогресс сохранён в буфере браузера. Вы можете возобновить передачу.';
  showAlert('warn', 'Можно продолжить', userMessage);

  setHidden(el.showcasePanel, true);
  setHidden(el.btnDownloadBrowser, true);
  setHidden(el.btnPickSave, true);
  setHidden(el.btnFallbackBuffer, true);
  setHidden(el.btnSaveAgain, true);
  setHidden(el.btnCancel, false);
  setHidden(el.btnResume, false);
  highlightDownDoneCTA(false);
}

function enterShowcaseDisconnected(userMessage) {
  if (state === 'FAILED' || state === 'DONE') return;
  state = 'IDLE';
  waitingForUserStorageChoice = false;
  pickerInFlight = false;
  stopThumbnailLoading();
  closeTransportOnly();

  setBadge('Нет соединения', 'warn');
  el.headline.textContent = 'Соединение с отправителем закрыто';
  el.subtext.textContent = 'Выбор ещё не запущен. Нажмите кнопку ниже, чтобы переподключиться к витрине файлов.';
  showAlert('warn', 'Соединение прервано', userMessage);

  setHidden(el.showcasePanel, true);
  setHidden(el.progressPanel, true);
  setHidden(el.btnCancel, true);
  setHidden(el.btnResume, true);
  setHidden(el.btnDownloadBrowser, false);
  el.btnDownloadBrowser.textContent = 'Подключиться снова';
}

function canResumeTransfer() {
  return (
    Boolean(resumeTokenBytes) &&
    Boolean(manifest) &&
    activeFiles.length > 0 &&
    (storageTier === 'opfs' || storageTier === 'memory') &&
    workerClient !== null &&
    (state === 'RECEIVING' || state === 'WAIT_RANGE_ACK' || state === 'WAIT_SELECT_ACK' || currentMode === MODE_RESUME)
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
  stopThumbnailLoading();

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

  setHidden(el.showcasePanel, true);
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

  const total = activeTotalSize;
  const received = Math.min(totalReceivedBytes, total);
  // Handle 0-byte files cleanly without NaN%
  const pct = total === 0 ? 100 : Math.min(100, Math.floor((received / total) * 100));

  el.progressBar.max = 100;
  el.progressBar.value = pct;
  el.progressPercent.textContent = `${pct}%`;
  el.progressBytes.textContent = `${formatBytes(received)} / ${formatBytes(total)}`;

  const activeFile = activeFiles[currentFileIndex];
  if (activeFile) {
    el.progressLabel.textContent = activeFiles.length > 1
      ? `Файл ${currentFileIndex + 1} из ${activeFiles.length}: ${activeFile.relPath}`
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
// 6. Showcase Tree, Lazy Thumbnails & Selection Helpers (Stage 3)
// ---------------------------------------------------------------------------
const TREE_COLLATOR = new Intl.Collator('ru', { numeric: true, sensitivity: 'base' });

function getBasename(relPath) {
  const idx = relPath.lastIndexOf('/');
  return idx >= 0 ? relPath.slice(idx + 1) : relPath;
}

function getFileTypeInfo(relPath) {
  const name = getBasename(relPath);
  const dot = name.lastIndexOf('.');
  const ext = dot > 0 && dot < name.length - 1 ? name.slice(dot + 1).toLowerCase() : '';
  if (['jpg', 'jpeg', 'png', 'webp', 'gif', 'heic', 'heif', 'bmp', 'tif', 'tiff', 'avif', 'svg'].includes(ext)) {
    return { badge: 'IMG', label: ext ? ext.toUpperCase() : 'Изображение', isImage: true };
  }
  if (['mp4', 'mov', 'mkv', 'avi', 'webm', 'm4v'].includes(ext)) {
    return { badge: 'VID', label: ext.toUpperCase(), isImage: false };
  }
  if (['mp3', 'wav', 'flac', 'aac', 'm4a', 'ogg', 'opus'].includes(ext)) {
    return { badge: 'AUD', label: ext.toUpperCase(), isImage: false };
  }
  if (ext === 'pdf') {
    return { badge: 'PDF', label: 'PDF', isImage: false };
  }
  if (['zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz'].includes(ext)) {
    return { badge: 'ARC', label: ext.toUpperCase(), isImage: false };
  }
  if (['doc', 'docx', 'rtf', 'odt', 'pages', 'xls', 'xlsx', 'ppt', 'pptx'].includes(ext)) {
    return { badge: 'DOC', label: ext.toUpperCase(), isImage: false };
  }
  if (['txt', 'md', 'csv', 'json', 'xml', 'log', 'yml', 'yaml'].includes(ext)) {
    return { badge: 'TXT', label: ext.toUpperCase(), isImage: false };
  }
  return { badge: 'FILE', label: ext ? ext.toUpperCase() : 'Файл', isImage: false };
}

function bytesToBase64(bytes) {
  let bin = '';
  const chunk = 0x8000;
  for (let i = 0; i < bytes.byteLength; i += chunk) {
    const slice = bytes.subarray(i, Math.min(i + chunk, bytes.byteLength));
    bin += String.fromCharCode(...slice);
  }
  return btoa(bin);
}

function buildShowcaseTree(files) {
  const root = {
    name: '',
    path: '',
    folders: new Map(),
    files: [],
    descendantFileIds: [],
    totalSize: 0,
  };

  for (const file of files) {
    const parts = file.relPath.split('/');
    let cur = root;
    for (let i = 0; i < parts.length - 1; i += 1) {
      const seg = parts[i];
      if (!cur.folders.has(seg)) {
        cur.folders.set(seg, {
          name: seg,
          path: cur.path ? `${cur.path}/${seg}` : seg,
          folders: new Map(),
          files: [],
          descendantFileIds: [],
          totalSize: 0,
        });
      }
      cur = cur.folders.get(seg);
    }
    cur.files.push(file);
  }

  function finalizeNode(node) {
    const sortedFolders = Array.from(node.folders.values()).sort((a, b) => TREE_COLLATOR.compare(a.name, b.name));
    node.sortedFolders = sortedFolders;
    node.files.sort((a, b) => TREE_COLLATOR.compare(getBasename(a.relPath), getBasename(b.relPath)));

    const ids = [];
    let size = 0;
    for (const sub of sortedFolders) {
      finalizeNode(sub);
      for (const fid of sub.descendantFileIds) {
        ids.push(fid);
      }
      size += sub.totalSize;
    }
    for (const f of node.files) {
      ids.push(f.id);
      size += f.size;
    }
    node.descendantFileIds = ids;
    node.totalSize = size;
  }

  finalizeNode(root);
  return root;
}

function stopThumbnailLoading() {
  if (thumbObserver) {
    thumbObserver.disconnect();
    thumbObserver = null;
  }
  thumbQueue = [];
  thumbInFlight = false;
}

function renderThumbnailIntoBox(fileId, dataUrl) {
  const box = thumbElements.get(fileId);
  if (!box) return;
  while (box.firstChild) {
    box.removeChild(box.firstChild);
  }
  const img = document.createElement('img');
  img.className = 'file-thumb-img';
  img.alt = '';
  img.loading = 'lazy';
  img.src = dataUrl;
  box.appendChild(img);
}

function pumpThumbnailQueue() {
  if (state !== 'SHOWCASE' || thumbInFlight || thumbQueue.length === 0) return;
  if (!cipher || !dc || dc.readyState !== 'open') return;
  const fileId = thumbQueue.shift();
  if (fileId === undefined || thumbCache.has(fileId)) {
    pumpThumbnailQueue();
    return;
  }
  thumbInFlight = true;
  sendEncrypted(encodeJsonInner(INNER_REQUEST_THUMBNAIL, { fileId, maxSide: 240 })).catch(() => {
    thumbInFlight = false;
  });
}

function enqueueThumbnail(fileId) {
  if (state !== 'SHOWCASE' || !manifest?.supportsThumbnails) return;
  if (thumbCache.has(fileId) || thumbQueue.includes(fileId)) return;
  thumbQueue.push(fileId);
  pumpThumbnailQueue();
}

function setupThumbnailObserver() {
  stopThumbnailLoading();
  if (!manifest?.supportsThumbnails || thumbElements.size === 0) return;

  if (typeof IntersectionObserver !== 'function') {
    for (const fileId of thumbElements.keys()) {
      enqueueThumbnail(fileId);
    }
    return;
  }

  thumbObserver = new IntersectionObserver(
    (entries) => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        const fid = Number.parseInt(entry.target.dataset.thumbFileId || '', 10);
        if (Number.isInteger(fid)) {
          thumbObserver?.unobserve(entry.target);
          if (thumbCache.has(fid)) {
            const cached = thumbCache.get(fid);
            if (cached) renderThumbnailIntoBox(fid, cached);
          } else {
            enqueueThumbnail(fid);
          }
        }
      }
    },
    { root: el.showcaseTree, rootMargin: '120px 0px', threshold: 0.01 },
  );

  for (const box of thumbElements.values()) {
    thumbObserver.observe(box);
  }
}

function updateSelectionUI() {
  if (!manifest) return;
  const supportsSelection = manifest.supportsSelection;

  for (const [fid, cb] of fileCheckboxes.entries()) {
    cb.checked = supportsSelection ? selectedIds.has(fid) : true;
    cb.disabled = !supportsSelection;
  }
  for (const entry of folderCheckboxes) {
    if (!supportsSelection) {
      entry.checkbox.checked = true;
      entry.checkbox.indeterminate = false;
      entry.checkbox.disabled = true;
      continue;
    }
    let checkedCount = 0;
    for (const fid of entry.fileIds) {
      if (selectedIds.has(fid)) checkedCount += 1;
    }
    entry.checkbox.disabled = false;
    if (checkedCount === 0) {
      entry.checkbox.checked = false;
      entry.checkbox.indeterminate = false;
    } else if (checkedCount === entry.fileIds.length) {
      entry.checkbox.checked = true;
      entry.checkbox.indeterminate = false;
    } else {
      entry.checkbox.checked = false;
      entry.checkbox.indeterminate = true;
    }
  }

  const chosen = supportsSelection ? manifest.files.filter((f) => selectedIds.has(f.id)) : manifest.files;
  const chosenCount = chosen.length;
  const chosenBytes = chosen.reduce((sum, f) => sum + f.size, 0);

  if (chosenCount === 0) {
    el.selectionSummary.textContent = 'Ничего не выбрано';
  } else if (chosenCount === 1) {
    el.selectionSummary.textContent = `Выбрано: 1 файл · ${formatBytes(chosenBytes)} · напрямую`;
  } else {
    el.selectionSummary.textContent = `Выбрано: ${formatFilesCount(chosenCount)} · ${formatBytes(chosenBytes)} · архив ZIP`;
  }

  el.btnDownloadSelected.disabled = !supportsSelection || chosenCount === 0;
  el.btnDownloadBuffer.disabled = !supportsSelection || chosenCount === 0;
  el.btnSelectAll.disabled = !supportsSelection || chosenCount === manifest.files.length;
  el.btnDeselectAll.disabled = !supportsSelection || chosenCount === 0;

  if (supportsSelection) {
    setHidden(el.btnSelectAll, false);
    setHidden(el.btnDeselectAll, false);
    setHidden(el.btnDownloadSelected, false);
    setHidden(el.compatNote, true);
    el.btnDownloadAll.className = 'btn btn-ghost';
    const canFallback = capabilities.hasFSA && (capabilities.hasOPFS || chosenBytes <= MAX_MEMORY_BYTES);
    setHidden(el.btnDownloadBuffer, !canFallback);
  } else {
    setHidden(el.btnSelectAll, true);
    setHidden(el.btnDeselectAll, true);
    setHidden(el.btnDownloadSelected, true);
    setHidden(el.compatNote, false);
    el.compatNote.textContent =
      'Отправитель использует предыдущую версию DownDone — выборочная загрузка недоступна, можно скачать весь набор целиком.';
    el.btnDownloadAll.className = 'btn btn-primary';
    const canFallback = capabilities.hasFSA && (capabilities.hasOPFS || manifest.totalSize <= MAX_MEMORY_BYTES);
    setHidden(el.btnDownloadBuffer, !canFallback);
  }
}

function renderShowcaseTree() {
  while (el.showcaseTree.firstChild) {
    el.showcaseTree.removeChild(el.showcaseTree.firstChild);
  }
  folderCheckboxes = [];
  fileCheckboxes = new Map();
  thumbElements = new Map();

  if (!manifest) return;
  const tree = buildShowcaseTree(manifest.files);
  const frag = document.createDocumentFragment();

  function appendFolderNodes(folderNode, parentContainer) {
    for (const sub of folderNode.sortedFolders) {
      const group = document.createElement('div');
      group.className = 'tree-folder-group';

      const row = document.createElement('div');
      row.className = 'tree-row';

      const toggleBtn = document.createElement('button');
      toggleBtn.type = 'button';
      toggleBtn.className = 'tree-folder-toggle';
      toggleBtn.textContent = '▾';
      toggleBtn.setAttribute('aria-expanded', 'true');
      toggleBtn.setAttribute('aria-label', `Свернуть или развернуть ${sub.name}`);

      const cb = document.createElement('input');
      cb.type = 'checkbox';
      cb.className = 'tree-check';
      cb.setAttribute('aria-label', `Выбрать папку ${sub.name}`);
      folderCheckboxes.push({ checkbox: cb, fileIds: sub.descendantFileIds });

      const label = document.createElement('div');
      label.className = 'tree-label';

      const nameWrap = document.createElement('div');
      nameWrap.className = 'tree-name-wrap';

      const nameEl = document.createElement('span');
      nameEl.className = 'tree-name tree-folder-name';
      nameEl.textContent = sub.name;

      const subEl = document.createElement('span');
      subEl.className = 'tree-sub';
      subEl.textContent = `Папка · ${formatFilesCount(sub.descendantFileIds.length)}`;

      nameWrap.appendChild(nameEl);
      nameWrap.appendChild(subEl);

      const sizeEl = document.createElement('span');
      sizeEl.className = 'tree-size';
      sizeEl.textContent = formatBytes(sub.totalSize);

      label.appendChild(nameWrap);
      label.appendChild(sizeEl);

      const childrenWrap = document.createElement('div');
      childrenWrap.className = 'tree-children';

      toggleBtn.addEventListener('click', () => {
        const isCollapsed = childrenWrap.classList.toggle('is-hidden');
        toggleBtn.textContent = isCollapsed ? '▸' : '▾';
        toggleBtn.setAttribute('aria-expanded', isCollapsed ? 'false' : 'true');
      });

      const toggleFolderSelection = (checked) => {
        if (!manifest?.supportsSelection) return;
        for (const fid of sub.descendantFileIds) {
          if (checked) selectedIds.add(fid);
          else selectedIds.delete(fid);
        }
        updateSelectionUI();
      };

      cb.addEventListener('change', () => {
        toggleFolderSelection(cb.checked);
      });

      label.addEventListener('click', () => {
        if (!manifest?.supportsSelection) return;
        const allChecked = sub.descendantFileIds.every((fid) => selectedIds.has(fid));
        toggleFolderSelection(!allChecked);
      });

      row.appendChild(toggleBtn);
      row.appendChild(cb);
      row.appendChild(label);
      group.appendChild(row);
      appendFolderNodes(sub, childrenWrap);
      group.appendChild(childrenWrap);
      parentContainer.appendChild(group);
    }

    for (const file of folderNode.files) {
      const row = document.createElement('div');
      row.className = 'tree-row';

      const cb = document.createElement('input');
      cb.type = 'checkbox';
      cb.className = 'tree-check';
      cb.setAttribute('aria-label', `Выбрать файл ${getBasename(file.relPath)}`);
      fileCheckboxes.set(file.id, cb);

      const typeInfo = getFileTypeInfo(file.relPath);
      const thumbBox = document.createElement('div');
      thumbBox.className = 'file-thumb-box';
      if (manifest.supportsThumbnails && file.hasThumb) {
        thumbBox.dataset.thumbFileId = String(file.id);
        thumbElements.set(file.id, thumbBox);
        if (thumbCache.has(file.id) && thumbCache.get(file.id)) {
          renderThumbnailIntoBox(file.id, thumbCache.get(file.id));
        } else {
          const tag = document.createElement('span');
          tag.className = 'file-type-tag is-image';
          tag.textContent = typeInfo.badge;
          thumbBox.appendChild(tag);
        }
      } else {
        const tag = document.createElement('span');
        tag.className = `file-type-tag${typeInfo.isImage ? ' is-image' : ''}`;
        tag.textContent = typeInfo.badge;
        thumbBox.appendChild(tag);
      }

      const label = document.createElement('div');
      label.className = 'tree-label';

      const nameWrap = document.createElement('div');
      nameWrap.className = 'tree-name-wrap';

      const nameEl = document.createElement('span');
      nameEl.className = 'tree-name';
      nameEl.textContent = getBasename(file.relPath);

      const subEl = document.createElement('span');
      subEl.className = 'tree-sub';
      subEl.textContent = typeInfo.label;

      nameWrap.appendChild(nameEl);
      nameWrap.appendChild(subEl);

      const sizeEl = document.createElement('span');
      sizeEl.className = 'tree-size';
      sizeEl.textContent = formatBytes(file.size);

      label.appendChild(nameWrap);
      label.appendChild(sizeEl);

      const toggleFileSelection = (checked) => {
        if (!manifest?.supportsSelection) return;
        if (checked) selectedIds.add(file.id);
        else selectedIds.delete(file.id);
        updateSelectionUI();
      };

      cb.addEventListener('change', () => {
        toggleFileSelection(cb.checked);
      });

      label.addEventListener('click', () => {
        if (!manifest?.supportsSelection) return;
        toggleFileSelection(!selectedIds.has(file.id));
      });

      row.appendChild(cb);
      row.appendChild(thumbBox);
      row.appendChild(label);
      parentContainer.appendChild(row);
    }
  }

  appendFolderNodes(tree, frag);
  el.showcaseTree.appendChild(frag);
  updateSelectionUI();
  setupThumbnailObserver();
}

async function enterShowcase() {
  if (!manifest) return;
  if (!capabilities.probed) {
    await probeCapabilities();
  } else {
    await refreshStorageEstimate();
  }

  state = 'SHOWCASE';
  selectedIds = new Set(manifest.files.map((f) => f.id));
  thumbCache.clear();

  el.fileName.textContent = manifest.shareName;
  el.fileDetails.textContent = manifest.isMultiFile
    ? `${formatBytes(manifest.totalSize)} · ${formatFilesCount(manifest.files.length)}`
    : `${formatBytes(manifest.totalSize)} · 1 файл`;
  setHidden(el.fileSummary, false);

  setBadge('Витрина файлов', 'active');
  el.headline.textContent = manifest.isMultiFile ? 'Выберите файлы для скачивания' : 'Готово к скачиванию';
  el.subtext.textContent = manifest.supportsSelection
    ? 'Отметьте нужные файлы или папки — переданы будут только выбранные оригиналы.'
    : 'Соединение зашифровано. Нажмите «Скачать всё» для сохранения на устройство.';

  setHidden(el.btnDownloadBrowser, true);
  setHidden(el.btnPickSave, true);
  setHidden(el.btnFallbackBuffer, true);
  setHidden(el.btnSaveAgain, true);
  setHidden(el.btnResume, true);
  setHidden(el.progressPanel, true);
  setHidden(el.btnCancel, false);
  setHidden(el.showcasePanel, false);
  hideAlert();

  renderShowcaseTree();
}

// ---------------------------------------------------------------------------
// 7. Transfer Protocol Flow
// ---------------------------------------------------------------------------
async function requestCurrentFile() {
  if (state === 'FAILED' || state === 'DONE' || !manifest) return;
  const file = activeFiles[currentFileIndex];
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
  setHidden(el.showcasePanel, true);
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

  if (storageTier === 'memory' && activeTotalSize > MAX_MEMORY_BYTES) {
    await abortAndFail(
      'MEMORY_LIMIT',
      `Размер передачи (${formatBytes(activeTotalSize)}) превышает безопасный лимит памяти браузера (256 МБ). Откройте ссылку в DownDone.`,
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

async function checkWorkerStorageQuota(targetMode, totalBytes = activeTotalSize, isZip = activeIsZip) {
  await refreshStorageEstimate();
  if (targetMode === 'opfs') {
    const required = isZip ? totalBytes * 2 : totalBytes;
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

  if (totalBytes > MAX_MEMORY_BYTES) {
    await stopDueToStorageLimit(
      'Ограничение браузера',
      'Файл превышает лимит браузера (256 МБ)',
      'Этот браузер не поддерживает потоковое сохранение на диск или OPFS. Чтобы скачать файл без ограничений, используйте DownDone.',
      'Рекомендуется открыть в DownDone',
      `Размер передачи: ${formatBytes(totalBytes)}. Загрузка в оперативную память браузера ограничена 256 МБ и не была запущена.`,
    );
    return false;
  }
  return true;
}

async function startShowcaseDownload({ selectAll, forceBuffer = false }) {
  if (!manifest || state !== 'SHOWCASE' || pickerInFlight) return;
  const targetFiles = selectAll
    ? manifest.files.slice()
    : manifest.files.filter((f) => selectedIds.has(f.id));
  if (targetFiles.length === 0) return;

  const totalSize = targetFiles.reduce((sum, f) => sum + f.size, 0);
  const isZip = targetFiles.length > 1;
  const baseSuggested = isZip ? manifest.shareName : getBasename(targetFiles[0].relPath);
  const suggestedName = sanitizeSuggestedFileName(baseSuggested, isZip);

  if (capabilities.hasFSA && !forceBuffer) {
    pickerInFlight = true;
    el.btnDownloadSelected.disabled = true;
    el.btnDownloadAll.disabled = true;
    el.btnDownloadBuffer.disabled = true;

    let handle;
    try {
      handle = await window.showSaveFilePicker({ suggestedName });
      fsaWritable = await handle.createWritable();
    } catch (err) {
      pickerInFlight = false;
      el.btnDownloadAll.disabled = false;
      updateSelectionUI();
      if (err && err.name === 'AbortError') {
        return;
      }
      fail('FSA_ERROR', `Не удалось открыть файл для записи: ${err?.message || err}`);
      return;
    }

    pickerInFlight = false;
    el.btnDownloadAll.disabled = false;
    storageTier = 'fsa';
    fsaZipWriter = isZip
      ? new ZipStreamWriter(async (chunk) => {
          if (!fsaWritable) throw new Error('Writable closed');
          await fsaWritable.write(chunk);
        })
      : null;
  } else {
    const targetMode = capabilities.hasOPFS ? 'opfs' : 'memory';
    if (!(await checkWorkerStorageQuota(targetMode, totalSize, isZip))) {
      return;
    }
    if (!workerClient) {
      workerClient = createWorkerClient();
      const initRes = await workerClient.call('init', { preferredMode: targetMode });
      storageTier = initRes.mode;
    }
    if (storageTier === 'memory' && totalSize > MAX_MEMORY_BYTES) {
      await abortAndFail(
        'MEMORY_LIMIT',
        `Размер передачи (${formatBytes(totalSize)}) превышает безопасный лимит памяти браузера (256 МБ). Откройте ссылку в DownDone.`,
      );
      return;
    }
  }

  stopThumbnailLoading();
  activeFiles = targetFiles;
  activeTotalSize = totalSize;
  activeIsZip = isZip;
  activeDownloadName = suggestedName;
  currentFileIndex = 0;
  expectedFileOffset = 0;
  requestedOffset = 0;
  totalReceivedBytes = 0;
  verifiedFiles = [];
  transferStartTime = performance.now();

  setHidden(el.showcasePanel, true);
  setHidden(el.progressPanel, false);
  setHidden(el.btnCancel, false);
  hideAlert();

  if (storageTier === 'fsa') {
    setBadge('Передача на диск', 'active');
    el.headline.textContent = 'Идёт прямая запись на диск';
    el.subtext.textContent = 'Данные расшифровываются и записываются напрямую в выбранный файл с проверкой SHA-256.';
  } else {
    setBadge('Передача', 'active');
    el.headline.textContent = 'Идёт загрузка файла';
    el.subtext.textContent =
      storageTier === 'opfs'
        ? 'Потоковое сохранение в защищённое хранилище браузера (OPFS) с проверкой SHA-256.'
        : 'Сохранение в памяти браузера с проверкой SHA-256.';
  }

  updateProgressUI(true);

  if (manifest.supportsSelection) {
    state = 'WAIT_SELECT_ACK';
    await sendEncrypted(encodeJsonInner(INNER_SELECT_FILES, { fileIds: activeFiles.map((f) => f.id) }));
  } else {
    await requestCurrentFile();
  }
}

async function handleSelectAck(payload) {
  if (!payload.ok) {
    await abortAndFail('SELECT_REJECTED', payload.reason || 'Отправитель отклонил выбранный набор файлов.');
    return;
  }
  if (payload.selectedCount !== activeFiles.length || payload.totalSize !== activeTotalSize) {
    await abortAndFail('SELECT_MISMATCH', 'Сервер/отправитель подтвердил несовпадающий набор файлов.');
    return;
  }
  await requestCurrentFile();
}

async function handleThumbnailData(pt) {
  const thumb = decodeThumbnailDataInner(pt);
  thumbInFlight = false;
  if (thumb.ok) {
    const dataUrl = `data:${thumb.mimeType};base64,${bytesToBase64(thumb.data)}`;
    thumbCache.set(thumb.fileId, dataUrl);
    if (state === 'SHOWCASE') {
      renderThumbnailIntoBox(thumb.fileId, dataUrl);
    }
  } else {
    thumbCache.set(thumb.fileId, null);
  }
  if (state === 'SHOWCASE') {
    pumpThumbnailQueue();
  }
}

async function startWithFsaPicker() {
  if (!manifest || !waitingForUserStorageChoice || pickerInFlight || state === 'FAILED' || state === 'DONE') {
    return;
  }
  pickerInFlight = true;
  el.btnPickSave.disabled = true;
  el.btnFallbackBuffer.disabled = true;

  const suggestedName = activeDownloadName;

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
  if (activeIsZip) {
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

  // Resume mode reuses the existing OPFS/memory worker and locked selection directly
  if (currentMode === MODE_RESUME && workerClient) {
    setHidden(el.progressPanel, false);
    setHidden(el.btnCancel, false);
    hideAlert();
    setBadge('Передача', 'active');
    el.headline.textContent = 'Идёт загрузка файла';
    el.subtext.textContent =
      storageTier === 'opfs'
        ? 'Потоковое сохранение в защищённое хранилище браузера (OPFS) с проверкой SHA-256.'
        : 'Сохранение в памяти браузера с проверкой SHA-256.';
    updateProgressUI(true);
    if (manifest.supportsSelection) {
      state = 'WAIT_SELECT_ACK';
      await sendEncrypted(encodeJsonInner(INNER_SELECT_FILES, { fileIds: activeFiles.map((f) => f.id) }));
    } else {
      await startWithWorkerTier(storageTier || 'opfs');
    }
    return;
  }

  await enterShowcase();
}

async function handleRangeAck(payload) {
  const file = activeFiles[currentFileIndex];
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
    if (activeIsZip && fsaZipWriter) {
      await fsaZipWriter.beginFile(file.relPath, { size: file.size });
    }
  } else if (workerClient) {
    await workerClient.call('openFile', { fileId: file.id, truncateTo: payload.acceptedOffset });
  }

  state = 'RECEIVING';
  updateProgressUI(true);
}

async function handleChunk(pt) {
  const file = activeFiles[currentFileIndex];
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
    if (activeIsZip && fsaZipWriter) {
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
  const file = activeFiles[currentFileIndex];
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
    if (activeIsZip && fsaZipWriter) {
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

  if (currentFileIndex < activeFiles.length) {
    setBadge('Передача', 'active');
    await requestCurrentFile();
    return;
  }

  // All selected files received and verified! Finalize storage BEFORE sending TRANSFER_COMPLETE_ACK.
  const downloadName = activeDownloadName;
  let ackMode;

  if (storageTier === 'fsa') {
    if (activeIsZip && fsaZipWriter) {
      await fsaZipWriter.finalize();
      fsaZipWriter = null;
    }
    await fsaWritable.close();
    fsaWritable = null;
    ackMode = 'disk_saved';
  } else if (storageTier === 'opfs') {
    ackMode = 'opfs_verified';
    if (activeIsZip) {
      setBadge('Сборка ZIP…', 'active');
      const zipRes = await workerClient.call('buildZipArchive', {
        entries: activeFiles.map((f) => ({ fileId: f.id, relPath: f.relPath })),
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
    if (activeIsZip) {
      setBadge('Сборка ZIP…', 'active');
      const zipRes = await workerClient.call('buildZipArchive', {
        entries: activeFiles.map((f) => ({ fileId: f.id, relPath: f.relPath })),
      });
      savedLocalOutput = {
        kind: 'blob',
        blob: zipRes.blob,
        downloadName,
      };
    } else {
      const blobRes = await workerClient.call('getMemoryBlob', { fileId: activeFiles[0].id });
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
    activeFiles.length > 1
      ? `Проверено ${formatFilesCount(verifiedFiles.length)} (${formatBytes(activeTotalSize)}).`
      : `SHA-256 совпал (${formatBytes(activeTotalSize)}).`,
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

  if (state === 'SHOWCASE') {
    if (innerType === INNER_THUMBNAIL_DATA) {
      await handleThumbnailData(pt);
      return;
    }
    await abortAndFail('PROTOCOL_ERROR', `Неожиданный тип сообщения 0x${innerType.toString(16)} в состоянии SHOWCASE.`);
    return;
  }

  if (state === 'WAIT_SELECT_ACK') {
    if (innerType === INNER_THUMBNAIL_DATA) {
      await handleThumbnailData(pt);
      return;
    }
    if (innerType !== INNER_SELECT_ACK) {
      await abortAndFail('PROTOCOL_ERROR', 'Ожидалось сообщение SELECT_ACK.');
      return;
    }
    const ack = decodeJsonInner(pt, INNER_SELECT_ACK);
    await handleSelectAck(ack);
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
      if (state === 'SHOWCASE') {
        enterShowcaseDisconnected(msg);
      } else if (canResumeTransfer()) {
        enterInterrupted(msg);
      } else {
        fail('CHANNEL_CLOSED', msg);
      }
    }
  };

  dc.onerror = () => {
    if (state !== 'DONE' && state !== 'FAILED' && state !== 'INTERRUPTED') {
      const msg = 'Ошибка канала передачи данных WebRTC.';
      if (state === 'SHOWCASE') {
        enterShowcaseDisconnected(msg);
      } else if (canResumeTransfer()) {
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
      if (state === 'SHOWCASE') {
        enterShowcaseDisconnected(NAT_FAILURE_MESSAGE);
      } else if (canResumeTransfer()) {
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
          if (state === 'SHOWCASE') {
            enterShowcaseDisconnected(NAT_FAILURE_MESSAGE);
          } else if (canResumeTransfer()) {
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
      if (state === 'SHOWCASE') {
        enterShowcaseDisconnected(NAT_FAILURE_MESSAGE);
      } else if (canResumeTransfer()) {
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
      const socket = ws;
      const sessionId = linkCreds.sessionId;
      const resuming = currentMode === MODE_RESUME;
      const proof = resuming
        ? await computeSignalingResumeProof(resumeTokenBytes, msg.nonce)
        : await computeSignalingInitialProof(linkCreds.secretBytes, msg.nonce);
      if (ws !== socket || socket?.readyState !== WebSocket.OPEN) return;
      socket.send(JSON.stringify({
        type: 'AUTH_RECEIVER',
        sessionId,
        mode: resuming ? 'resume' : 'initial',
        proof,
      }));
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
        if (state === 'SHOWCASE') {
          enterShowcaseDisconnected('Отправитель временно завершил соединение.');
        } else if (canResumeTransfer()) {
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

el.btnSelectAll.addEventListener('click', () => {
  if (!manifest || state !== 'SHOWCASE' || !manifest.supportsSelection) return;
  selectedIds = new Set(manifest.files.map((f) => f.id));
  updateSelectionUI();
});

el.btnDeselectAll.addEventListener('click', () => {
  if (!manifest || state !== 'SHOWCASE' || !manifest.supportsSelection) return;
  selectedIds.clear();
  updateSelectionUI();
});

el.btnDownloadSelected.addEventListener('click', () => {
  void startShowcaseDownload({ selectAll: false, forceBuffer: false });
});

el.btnDownloadAll.addEventListener('click', () => {
  void startShowcaseDownload({ selectAll: true, forceBuffer: false });
});

el.btnDownloadBuffer.addEventListener('click', () => {
  const selectAll = !manifest?.supportsSelection;
  void startShowcaseDownload({ selectAll, forceBuffer: true });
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
  stopThumbnailLoading();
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
  startSignalingConnection(MODE_INITIAL);
}
