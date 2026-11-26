/**
 * Dedicated Web Worker for OPFS SyncAccessHandle streaming storage (Tier 2)
 * and capped in-memory fallback (Tier 3, max 256 MiB).
 *
 * - Strictly serialized FIFO command queue
 * - Opaque sanitized filenames only (never user-provided paths on OPFS)
 * - Exact return-value verification on every SyncAccessHandle read() and write()
 * - Streaming SHA-256 in 2 MiB chunks (never loads whole files into RAM)
 */

import { StreamingSHA256 } from './sha256-stream.js';
import { ZipStreamWriter } from './zip-stream.js';

export const MAX_MEMORY_BYTES = 256 * 1024 * 1024; // 256 MiB hard cap
const HASH_READ_CHUNK_BYTES = 2 * 1024 * 1024; // 2 MiB

let storageMode = null; // 'opfs' | 'memory'
let opfsRoot = null;
let opfsDirName = null;
let opfsDirHandle = null;
let releaseSessionLock = null;

/**
 * OPFS file records: fileId -> { opfsFileName, fileHandle, syncHandle, size }
 * Memory file records: fileId -> { chunks: Uint8Array[], size: number }
 */
const files = new Map();
let totalMemoryBytes = 0;

function randomHex(byteLen) {
  const buf = new Uint8Array(byteLen);
  globalThis.crypto.getRandomValues(buf);
  let out = '';
  for (let i = 0; i < buf.length; i += 1) {
    out += buf[i].toString(16).padStart(2, '0');
  }
  return out;
}

function makeOpaqueFileName(prefix, fileId) {
  const safeId = Number.isInteger(fileId) && fileId >= 0 ? String(fileId) : '0';
  return `${prefix}_${safeId}_${randomHex(8)}.bin`;
}

function writeAllSync(syncHandle, data, offset) {
  let pos = 0;
  while (pos < data.byteLength) {
    const slice = pos === 0 ? data : data.subarray(pos);
    const written = syncHandle.write(slice, { at: offset + pos });
    if (!Number.isInteger(written) || written <= 0 || written > slice.byteLength) {
      throw new Error(`OPFS SyncAccessHandle.write failed: expected ${slice.byteLength}, wrote ${written}`);
    }
    pos += written;
  }
  if (pos !== data.byteLength) {
    throw new Error(`OPFS short write: ${pos} !== ${data.byteLength}`);
  }
}

function readExactSync(syncHandle, targetBuf, offset) {
  let pos = 0;
  while (pos < targetBuf.byteLength) {
    const view = pos === 0 ? targetBuf : targetBuf.subarray(pos);
    const bytesRead = syncHandle.read(view, { at: offset + pos });
    if (!Number.isInteger(bytesRead) || bytesRead <= 0 || bytesRead > view.byteLength) {
      throw new Error(`OPFS SyncAccessHandle.read failed at ${offset + pos}: got ${bytesRead}`);
    }
    pos += bytesRead;
  }
}

function acquireSessionLock(dirName) {
  if (typeof navigator === 'undefined' || !navigator.locks || typeof navigator.locks.request !== 'function') {
    return Promise.resolve();
  }
  return new Promise((resolveAcquired) => {
    navigator.locks
      .request(`dd_p2p_lock_${dirName}`, () => {
        resolveAcquired();
        return new Promise((resolveRelease) => {
          releaseSessionLock = resolveRelease;
        });
      })
      .catch(() => {
        resolveAcquired();
      });
  });
}

function releaseLock() {
  if (releaseSessionLock) {
    const fn = releaseSessionLock;
    releaseSessionLock = null;
    fn();
  }
}

async function sweepStaleOpfsDirs(root, activeDirName) {
  if (
    typeof navigator === 'undefined' ||
    !navigator.locks ||
    typeof navigator.locks.request !== 'function' ||
    typeof root.entries !== 'function'
  ) {
    return;
  }
  const staleCandidates = [];
  try {
    for await (const [name, handle] of root.entries()) {
      if (handle && handle.kind === 'directory' && name.startsWith('dd_p2p_') && name !== activeDirName) {
        staleCandidates.push(name);
      }
    }
  } catch {
    return;
  }
  for (const staleName of staleCandidates) {
    try {
      await navigator.locks.request(
        `dd_p2p_lock_${staleName}`,
        { ifAvailable: true },
        async (lock) => {
          if (!lock) return; // Actively held by another live tab/worker
          try {
            await root.removeEntry(staleName, { recursive: true });
          } catch {
            // ignore
          }
        },
      );
    } catch {
      // ignore
    }
  }
}

async function initStorage(preferredMode) {
  if (preferredMode !== 'memory' && typeof navigator !== 'undefined' && navigator.storage?.getDirectory) {
    let dirName = null;
    let root = null;
    try {
      root = await navigator.storage.getDirectory();
      dirName = `dd_p2p_${randomHex(8)}`;
      await acquireSessionLock(dirName);
      const dir = await root.getDirectoryHandle(dirName, { create: true });

      // Sweep any unlocked stale dd_p2p_* directories from previously closed/crashed tabs
      await sweepStaleOpfsDirs(root, dirName);

      // Probe SyncAccessHandle support
      const probeName = `probe_${randomHex(4)}.bin`;
      const probeHandle = await dir.getFileHandle(probeName, { create: true });
      if (typeof probeHandle.createSyncAccessHandle !== 'function') {
        await dir.removeEntry(probeName);
        await root.removeEntry(dirName, { recursive: true });
        releaseLock();
        throw new Error('createSyncAccessHandle unavailable');
      }
      const sync = await probeHandle.createSyncAccessHandle();
      try {
        const testBytes = new Uint8Array([0x44, 0x44]);
        writeAllSync(sync, testBytes, 0);
        const readBack = new Uint8Array(2);
        readExactSync(sync, readBack, 0);
        if (readBack[0] !== 0x44 || readBack[1] !== 0x44) {
          throw new Error('OPFS probe readback mismatch');
        }
        sync.truncate(0);
        sync.flush();
      } finally {
        sync.close();
      }
      await dir.removeEntry(probeName);

      opfsRoot = root;
      opfsDirName = dirName;
      opfsDirHandle = dir;
      storageMode = 'opfs';
      return { mode: 'opfs', opfsDirName };
    } catch {
      if (root && dirName) {
        try {
          await root.removeEntry(dirName, { recursive: true });
        } catch {
          // ignore
        }
      }
      releaseLock();
      // Fall through to memory mode
    }
  }

  storageMode = 'memory';
  totalMemoryBytes = 0;
  return { mode: 'memory', maxMemoryBytes: MAX_MEMORY_BYTES };
}

async function openFile({ fileId, truncateTo = 0 }) {
  if (!Number.isInteger(fileId) || fileId < 0) {
    throw new Error('Invalid fileId');
  }
  if (!Number.isSafeInteger(truncateTo) || truncateTo < 0) {
    throw new Error('Invalid truncateTo');
  }

  if (storageMode === 'opfs') {
    let rec = files.get(fileId);
    if (!rec) {
      const opfsFileName = makeOpaqueFileName('f', fileId);
      const fileHandle = await opfsDirHandle.getFileHandle(opfsFileName, { create: true });
      const syncHandle = await fileHandle.createSyncAccessHandle();
      rec = { opfsFileName, fileHandle, syncHandle, size: 0 };
      files.set(fileId, rec);
    } else if (!rec.syncHandle) {
      rec.syncHandle = await rec.fileHandle.createSyncAccessHandle();
    }

    rec.syncHandle.truncate(truncateTo);
    rec.syncHandle.flush();
    rec.size = truncateTo;
    return { ok: true, size: rec.size };
  }

  if (storageMode === 'memory') {
    const existing = files.get(fileId);
    if (existing) {
      totalMemoryBytes -= existing.size;
    }
    if (truncateTo > 0 && existing) {
      // Retain first truncateTo bytes
      const kept = [];
      let remaining = truncateTo;
      for (const c of existing.chunks) {
        if (remaining <= 0) break;
        if (c.byteLength <= remaining) {
          kept.push(c);
          remaining -= c.byteLength;
        } else {
          kept.push(c.slice(0, remaining));
          remaining = 0;
        }
      }
      const actualSize = truncateTo - remaining;
      totalMemoryBytes += actualSize;
      files.set(fileId, { chunks: kept, size: actualSize });
      return { ok: true, size: actualSize };
    }
    files.set(fileId, { chunks: [], size: 0 });
    return { ok: true, size: 0 };
  }

  throw new Error('Worker storage not initialized');
}

async function writeChunk({ fileId, offset, buffer }) {
  const rec = files.get(fileId);
  if (!rec) {
    throw new Error(`File ${fileId} not open`);
  }
  const chunk = new Uint8Array(buffer);
  if (chunk.byteLength === 0) {
    throw new Error('Zero-byte chunk is not permitted');
  }

  if (storageMode === 'opfs') {
    if (!rec.syncHandle) {
      throw new Error(`OPFS handle for file ${fileId} is closed`);
    }
    if (offset !== rec.size) {
      throw new Error(`Non-sequential OPFS write: offset=${offset}, expected=${rec.size}`);
    }
    writeAllSync(rec.syncHandle, chunk, offset);
    rec.size += chunk.byteLength;
    return { written: chunk.byteLength, size: rec.size };
  }

  if (storageMode === 'memory') {
    if (offset !== rec.size) {
      throw new Error(`Non-sequential memory write: offset=${offset}, expected=${rec.size}`);
    }
    if (totalMemoryBytes + chunk.byteLength > MAX_MEMORY_BYTES) {
      throw new Error('MEMORY_LIMIT_EXCEEDED');
    }
    rec.chunks.push(chunk);
    rec.size += chunk.byteLength;
    totalMemoryBytes += chunk.byteLength;
    return { written: chunk.byteLength, size: rec.size };
  }

  throw new Error('Worker storage not initialized');
}

async function truncateFile({ fileId, size }) {
  const rec = files.get(fileId);
  if (!rec) {
    throw new Error(`File ${fileId} not found`);
  }
  if (!Number.isSafeInteger(size) || size < 0) {
    throw new Error('Invalid truncate size');
  }

  if (storageMode === 'opfs') {
    if (!rec.syncHandle) {
      rec.syncHandle = await rec.fileHandle.createSyncAccessHandle();
    }
    rec.syncHandle.truncate(size);
    rec.syncHandle.flush();
    rec.size = size;
    return { size: rec.size };
  }

  if (storageMode === 'memory') {
    if (size >= rec.size) {
      return { size: rec.size };
    }
    totalMemoryBytes -= rec.size;
    const kept = [];
    let remaining = size;
    for (const c of rec.chunks) {
      if (remaining <= 0) break;
      if (c.byteLength <= remaining) {
        kept.push(c);
        remaining -= c.byteLength;
      } else {
        kept.push(c.slice(0, remaining));
        remaining = 0;
      }
    }
    rec.chunks = kept;
    rec.size = size - remaining;
    totalMemoryBytes += rec.size;
    return { size: rec.size };
  }

  throw new Error('Worker storage not initialized');
}

async function computeTailHash({ fileId, offset, tailLength = 65536 }) {
  const rec = files.get(fileId);
  if (!rec) {
    throw new Error(`File ${fileId} not found for tailHash`);
  }
  const effectiveOffset = Math.min(offset, rec.size);
  const len = Math.min(effectiveOffset, tailLength);
  if (len <= 0) {
    return { offset: 0, tailHash: null };
  }
  const start = effectiveOffset - len;
  const hasher = new StreamingSHA256();

  if (storageMode === 'opfs') {
    if (!rec.syncHandle) {
      rec.syncHandle = await rec.fileHandle.createSyncAccessHandle();
    }
    const readBuf = new Uint8Array(Math.min(len, HASH_READ_CHUNK_BYTES));
    let pos = start;
    let remaining = len;
    while (remaining > 0) {
      const toRead = Math.min(remaining, readBuf.byteLength);
      const slice = toRead === readBuf.byteLength ? readBuf : readBuf.subarray(0, toRead);
      readExactSync(rec.syncHandle, slice, pos);
      hasher.update(slice);
      pos += toRead;
      remaining -= toRead;
    }
    return { offset: effectiveOffset, tailHash: hasher.digestHex() };
  }

  if (storageMode === 'memory') {
    let cursor = 0;
    for (const c of rec.chunks) {
      const chunkEnd = cursor + c.byteLength;
      if (chunkEnd > start && cursor < effectiveOffset) {
        const s = Math.max(0, start - cursor);
        const e = Math.min(c.byteLength, effectiveOffset - cursor);
        hasher.update(c.subarray(s, e));
      }
      cursor = chunkEnd;
    }
    return { offset: effectiveOffset, tailHash: hasher.digestHex() };
  }

  throw new Error('Worker storage not initialized');
}

async function finalizeAndHash({ fileId, expectedSize }) {
  const rec = files.get(fileId);
  if (!rec) {
    throw new Error(`File ${fileId} not found`);
  }
  if (!Number.isSafeInteger(expectedSize) || expectedSize < 0) {
    throw new Error('Invalid expectedSize');
  }

  const hasher = new StreamingSHA256();

  if (storageMode === 'opfs') {
    if (rec.size !== expectedSize) {
      throw new Error(`OPFS tracked size mismatch: expected ${expectedSize}, written ${rec.size}`);
    }
    if (!rec.syncHandle) {
      rec.syncHandle = await rec.fileHandle.createSyncAccessHandle();
    }
    rec.syncHandle.truncate(expectedSize);
    rec.syncHandle.flush();
    const actualSize = rec.syncHandle.getSize();
    if (actualSize !== expectedSize) {
      throw new Error(`OPFS final size mismatch: expected ${expectedSize}, actual ${actualSize}`);
    }
    rec.size = actualSize;

    // Stream file in 2 MiB chunks without ever loading the whole file into RAM
    const readBuf = new Uint8Array(Math.min(Math.max(expectedSize, 1), HASH_READ_CHUNK_BYTES));
    let pos = 0;
    while (pos < expectedSize) {
      const toRead = Math.min(expectedSize - pos, readBuf.byteLength);
      const slice = toRead === readBuf.byteLength ? readBuf : readBuf.subarray(0, toRead);
      readExactSync(rec.syncHandle, slice, pos);
      hasher.update(slice);
      pos += toRead;
    }

    // Close SyncAccessHandle so main thread can access FileSystemFileHandle.getFile()
    rec.syncHandle.close();
    rec.syncHandle = null;

    return {
      sha256: hasher.digestHex(),
      size: expectedSize,
      opfsDirName,
      opfsFileName: rec.opfsFileName,
    };
  }

  if (storageMode === 'memory') {
    if (rec.size !== expectedSize) {
      throw new Error(`Memory file size mismatch: expected ${expectedSize}, actual ${rec.size}`);
    }
    for (const c of rec.chunks) {
      hasher.update(c);
    }
    return {
      sha256: hasher.digestHex(),
      size: expectedSize,
    };
  }

  throw new Error('Worker storage not initialized');
}

/**
 * Assemble multiple verified files into a single streaming STORE ZIP archive.
 * - In OPFS mode: streams each file in 2 MiB chunks directly into an opaque OPFS .zip file,
 *   then deletes individual temp files and returns { opfsDirName, opfsFileName, size }.
 * - In Memory mode: produces a Blob directly (bounded by MAX_MEMORY_BYTES).
 */
async function buildZipArchive({ entries }) {
  if (!Array.isArray(entries) || entries.length === 0) {
    throw new Error('buildZipArchive requires non-empty entries');
  }

  if (storageMode === 'opfs') {
    const zipFileName = makeOpaqueFileName('archive', 0);
    const zipHandle = await opfsDirHandle.getFileHandle(zipFileName, { create: true });
    const zipSync = await zipHandle.createSyncAccessHandle();
    let zipOffset = 0;

    try {
      const zip = new ZipStreamWriter((chunk) => {
        writeAllSync(zipSync, chunk, zipOffset);
        zipOffset += chunk.byteLength;
      });

      const copyBuf = new Uint8Array(HASH_READ_CHUNK_BYTES);

      for (const entry of entries) {
        const rec = files.get(entry.fileId);
        if (!rec) {
          throw new Error(`Missing OPFS file for id ${entry.fileId}`);
        }
        await zip.beginFile(entry.relPath, { size: rec.size });
        if (rec.size > 0) {
          const srcSync = rec.syncHandle || (await rec.fileHandle.createSyncAccessHandle());
          try {
            let pos = 0;
            while (pos < rec.size) {
              const toRead = Math.min(rec.size - pos, copyBuf.byteLength);
              const slice = toRead === copyBuf.byteLength ? copyBuf : copyBuf.subarray(0, toRead);
              readExactSync(srcSync, slice, pos);
              await zip.writeChunk(slice);
              pos += toRead;
            }
          } finally {
            srcSync.close();
            rec.syncHandle = null;
          }
        }
        await zip.endFile();
      }

      await zip.finalize();
      zipSync.truncate(zipOffset);
      zipSync.flush();
    } finally {
      zipSync.close();
    }

    // Remove individual source temp files now that archive is built
    for (const entry of entries) {
      const rec = files.get(entry.fileId);
      if (rec) {
        try {
          await opfsDirHandle.removeEntry(rec.opfsFileName);
        } catch {
          // ignore
        }
        files.delete(entry.fileId);
      }
    }

    return {
      mode: 'opfs',
      opfsDirName,
      opfsFileName: zipFileName,
      size: zipOffset,
    };
  }

  if (storageMode === 'memory') {
    const zipChunks = [];
    let zipBytes = 0;
    const zip = new ZipStreamWriter((chunk) => {
      zipBytes += chunk.byteLength;
      zipChunks.push(chunk);
    });

    for (const entry of entries) {
      const rec = files.get(entry.fileId);
      if (!rec) {
        throw new Error(`Missing memory file for id ${entry.fileId}`);
      }
      await zip.beginFile(entry.relPath, { size: rec.size });
      for (const c of rec.chunks) {
        await zip.writeChunk(c);
      }
      await zip.endFile();
    }

    await zip.finalize();
    const blob = new Blob(zipChunks, { type: 'application/zip' });
    files.clear();
    totalMemoryBytes = 0;
    return {
      mode: 'memory',
      blob,
      size: zipBytes,
    };
  }

  throw new Error('Worker storage not initialized');
}

async function getMemoryBlob({ fileId, mimeType = 'application/octet-stream' }) {
  if (storageMode !== 'memory') {
    throw new Error('getMemoryBlob is only available in memory mode');
  }
  const rec = files.get(fileId);
  if (!rec) {
    throw new Error(`Memory file ${fileId} not found`);
  }
  const size = rec.size;
  const blob = new Blob(rec.chunks, { type: mimeType });
  files.clear();
  totalMemoryBytes = 0;
  return { blob, size };
}

async function cleanup() {
  if (storageMode === 'opfs') {
    for (const rec of files.values()) {
      if (rec.syncHandle) {
        try {
          rec.syncHandle.close();
        } catch {
          // ignore
        }
        rec.syncHandle = null;
      }
    }
    files.clear();
    if (opfsRoot && opfsDirName) {
      try {
        await opfsRoot.removeEntry(opfsDirName, { recursive: true });
      } catch {
        // ignore
      }
    }
    opfsDirHandle = null;
    opfsDirName = null;
    releaseLock();
  } else {
    files.clear();
    totalMemoryBytes = 0;
  }
  return { ok: true };
}

async function dispatch(cmd, payload) {
  switch (cmd) {
    case 'init':
      return initStorage(payload?.preferredMode);
    case 'openFile':
      return openFile(payload);
    case 'writeChunk':
      return writeChunk(payload);
    case 'truncateFile':
      return truncateFile(payload);
    case 'computeTailHash':
      return computeTailHash(payload);
    case 'finalizeAndHash':
      return finalizeAndHash(payload);
    case 'buildZipArchive':
      return buildZipArchive(payload);
    case 'getMemoryBlob':
      return getMemoryBlob(payload);
    case 'cleanup':
      return cleanup();
    default:
      throw new Error(`Unknown worker command: ${cmd}`);
  }
}

// Strictly serialized FIFO command queue
let commandQueue = Promise.resolve();

if (typeof self !== 'undefined' && typeof self.addEventListener === 'function') {
  self.addEventListener('message', (event) => {
    const { id, cmd, payload } = event.data || {};
    commandQueue = commandQueue.then(async () => {
      try {
        const result = await dispatch(cmd, payload);
        self.postMessage({ id, ok: true, result });
      } catch (err) {
        self.postMessage({
          id,
          ok: false,
          error: err instanceof Error ? err.message : String(err),
        });
      }
    });
  });
}
