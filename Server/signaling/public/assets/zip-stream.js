/**
 * Pure JavaScript streaming uncompressed ZIP writer (STORE, method 0) with UTF-8 & ZIP64 support.
 * Zero dependencies. Writes directly to an async sink callback without buffering file data in RAM.
 */

const textEncoder = new TextEncoder();

const SIG_LOCAL_FILE_HEADER = 0x04034b50;
const SIG_DATA_DESCRIPTOR = 0x08074b50;
const SIG_CENTRAL_DIR_HEADER = 0x02014b50;
const SIG_ZIP64_EOCD = 0x06064b50;
const SIG_ZIP64_EOCD_LOCATOR = 0x07064b50;
const SIG_EOCD = 0x06054b50;

const FLAG_DATA_DESCRIPTOR = 0x0008;
const FLAG_UTF8 = 0x0800;
const FLAGS_STREAM = FLAG_DATA_DESCRIPTOR | FLAG_UTF8;

const ZIP64_LIMIT_32 = 0xffffffffn;
const ZIP64_LIMIT_16 = 0xffff;

// IEEE 802.3 CRC-32 lookup table
const CRC32_TABLE = new Uint32Array(256);
for (let i = 0; i < 256; i += 1) {
  let c = i;
  for (let k = 0; k < 8; k += 1) {
    c = (c & 1) !== 0 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  }
  CRC32_TABLE[i] = c >>> 0;
}

export function crc32Update(crc, bytes) {
  let c = (crc ^ 0xffffffff) >>> 0;
  for (let i = 0; i < bytes.byteLength; i += 1) {
    c = CRC32_TABLE[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function encodeDosDateTime(date) {
  const d = date instanceof Date ? date : new Date();
  let year = d.getFullYear();
  if (year < 1980) year = 1980;
  if (year > 2107) year = 2107;
  const dosTime =
    ((d.getHours() & 0x1f) << 11) |
    ((d.getMinutes() & 0x3f) << 5) |
    ((d.getSeconds() >>> 1) & 0x1f);
  const dosDate =
    (((year - 1980) & 0x7f) << 9) |
    (((d.getMonth() + 1) & 0x0f) << 5) |
    (d.getDate() & 0x1f);
  return { dosTime, dosDate };
}

function sanitizeZipPath(relPath) {
  if (typeof relPath !== 'string' || relPath.length === 0) {
    throw new Error('ZIP entry path must be non-empty');
  }
  if (relPath.startsWith('/') || relPath.startsWith('\\') || relPath.includes('\\')) {
    throw new Error(`Invalid ZIP entry path: ${relPath}`);
  }
  const parts = relPath.split('/');
  for (const part of parts) {
    if (part.length === 0 || part === '.' || part === '..') {
      throw new Error(`Unsafe ZIP entry path: ${relPath}`);
    }
  }
  return relPath;
}

export class ZipStreamWriter {
  /**
   * @param {(chunk: Uint8Array) => Promise<void> | void} sink
   * @param {{ forceZip64?: boolean }} [options]
   */
  constructor(sink, options = {}) {
    if (typeof sink !== 'function') {
      throw new TypeError('ZipStreamWriter requires a sink function');
    }
    this._sink = sink;
    this._forceZip64 = Boolean(options.forceZip64);
    this._bytesWritten = 0n;
    this._entries = [];
    this._current = null;
    this._finalized = false;
  }

  get bytesWritten() {
    return this._bytesWritten;
  }

  async _emit(buf) {
    if (buf.byteLength === 0) return;
    await this._sink(buf);
    this._bytesWritten += BigInt(buf.byteLength);
  }

  /**
   * Start a new file entry in the ZIP stream.
   * @param {string} relPath
   * @param {{ size?: number | bigint, mtime?: Date }} [meta]
   */
  async beginFile(relPath, meta = {}) {
    if (this._finalized) {
      throw new Error('ZipStreamWriter already finalized');
    }
    if (this._current) {
      throw new Error('Previous ZIP entry was not ended');
    }

    const safePath = sanitizeZipPath(relPath);
    const nameBytes = textEncoder.encode(safePath);
    if (nameBytes.byteLength > 0xffff) {
      throw new Error('ZIP entry filename exceeds 65535 bytes');
    }

    const expectedSize = meta.size !== undefined ? BigInt(meta.size) : 0n;
    const localHeaderOffset = this._bytesWritten;
    const useZip64Entry =
      this._forceZip64 ||
      expectedSize >= ZIP64_LIMIT_32 ||
      localHeaderOffset >= ZIP64_LIMIT_32;

    const { dosTime, dosDate } = encodeDosDateTime(meta.mtime);

    // Build optional ZIP64 extra field for Local File Header (required when using 64-bit Data Descriptor)
    let extra = new Uint8Array(0);
    if (useZip64Entry) {
      extra = new Uint8Array(20);
      const ev = new DataView(extra.buffer);
      ev.setUint16(0, 0x0001, true); // ZIP64 Extended Information Extra Field
      ev.setUint16(2, 16, true); // 8B uncompSize + 8B compSize
      ev.setBigUint64(4, 0n, true); // 0 when data descriptor bit 3 is set
      ev.setBigUint64(12, 0n, true);
    }

    const header = new Uint8Array(30 + nameBytes.byteLength + extra.byteLength);
    const view = new DataView(header.buffer);
    view.setUint32(0, SIG_LOCAL_FILE_HEADER, true);
    view.setUint16(4, useZip64Entry ? 45 : 20, true); // Version needed
    view.setUint16(6, FLAGS_STREAM, true); // Bit 3 (Data Descriptor) + Bit 11 (UTF-8)
    view.setUint16(8, 0, true); // Method 0 = STORE
    view.setUint16(10, dosTime, true);
    view.setUint16(12, dosDate, true);
    view.setUint32(14, 0, true); // CRC-32 (deferred to data descriptor)
    view.setUint32(18, 0, true); // Compressed size (deferred)
    view.setUint32(22, 0, true); // Uncompressed size (deferred)
    view.setUint16(26, nameBytes.byteLength, true);
    view.setUint16(28, extra.byteLength, true);
    header.set(nameBytes, 30);
    if (extra.byteLength > 0) {
      header.set(extra, 30 + nameBytes.byteLength);
    }

    await this._emit(header);

    this._current = {
      nameBytes,
      dosTime,
      dosDate,
      localHeaderOffset,
      useZip64Entry,
      crc32: 0,
      size: 0n,
    };
  }

  /**
   * Stream a payload chunk into the current ZIP entry.
   * @param {Uint8Array | ArrayBuffer | ArrayBufferView} chunk
   */
  async writeChunk(chunk) {
    if (!this._current) {
      throw new Error('No active ZIP entry');
    }
    const data =
      chunk instanceof Uint8Array
        ? chunk
        : chunk instanceof ArrayBuffer
          ? new Uint8Array(chunk)
          : new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);

    if (data.byteLength === 0) return;

    const nextSize = this._current.size + BigInt(data.byteLength);
    if (!this._current.useZip64Entry && nextSize >= ZIP64_LIMIT_32) {
      throw new Error('ZIP entry exceeded 4 GiB without ZIP64 header');
    }

    this._current.crc32 = crc32Update(this._current.crc32, data);
    this._current.size = nextSize;
    await this._emit(data);
  }

  /**
   * Finish the current entry and emit its Data Descriptor.
   */
  async endFile() {
    if (!this._current) {
      throw new Error('No active ZIP entry to end');
    }
    const entry = this._current;
    this._current = null;

    if (entry.useZip64Entry) {
      const dd = new Uint8Array(24);
      const view = new DataView(dd.buffer);
      view.setUint32(0, SIG_DATA_DESCRIPTOR, true);
      view.setUint32(4, entry.crc32 >>> 0, true);
      view.setBigUint64(8, entry.size, true);
      view.setBigUint64(16, entry.size, true);
      await this._emit(dd);
    } else {
      const dd = new Uint8Array(16);
      const view = new DataView(dd.buffer);
      view.setUint32(0, SIG_DATA_DESCRIPTOR, true);
      view.setUint32(4, entry.crc32 >>> 0, true);
      view.setUint32(8, Number(entry.size), true);
      view.setUint32(12, Number(entry.size), true);
      await this._emit(dd);
    }

    this._entries.push(entry);
    return { crc32: entry.crc32 >>> 0, size: entry.size };
  }

  /**
   * Write the Central Directory and End of Central Directory (including ZIP64 if required).
   */
  async finalize() {
    if (this._finalized) {
      throw new Error('ZipStreamWriter already finalized');
    }
    if (this._current) {
      throw new Error('Cannot finalize ZIP while a file entry is still open');
    }
    this._finalized = true;

    const cdStartOffset = this._bytesWritten;

    for (const entry of this._entries) {
      const needZip64Size = this._forceZip64 || entry.size >= ZIP64_LIMIT_32;
      const needZip64Offset = this._forceZip64 || entry.localHeaderOffset >= ZIP64_LIMIT_32;
      const needZip64 = needZip64Size || needZip64Offset;

      let extra = new Uint8Array(0);
      if (needZip64) {
        const extraDataSize = (needZip64Size ? 16 : 0) + (needZip64Offset ? 8 : 0);
        extra = new Uint8Array(4 + extraDataSize);
        const ev = new DataView(extra.buffer);
        ev.setUint16(0, 0x0001, true);
        ev.setUint16(2, extraDataSize, true);
        let pos = 4;
        if (needZip64Size) {
          ev.setBigUint64(pos, entry.size, true);
          pos += 8;
          ev.setBigUint64(pos, entry.size, true);
          pos += 8;
        }
        if (needZip64Offset) {
          ev.setBigUint64(pos, entry.localHeaderOffset, true);
        }
      }

      const cdh = new Uint8Array(46 + entry.nameBytes.byteLength + extra.byteLength);
      const view = new DataView(cdh.buffer);
      view.setUint32(0, SIG_CENTRAL_DIR_HEADER, true);
      view.setUint16(4, (3 << 8) | (needZip64 ? 45 : 20), true); // Version made by: Unix
      view.setUint16(6, needZip64 || entry.useZip64Entry ? 45 : 20, true); // Version needed
      view.setUint16(8, FLAGS_STREAM, true);
      view.setUint16(10, 0, true); // STORE
      view.setUint16(12, entry.dosTime, true);
      view.setUint16(14, entry.dosDate, true);
      view.setUint32(16, entry.crc32 >>> 0, true);
      view.setUint32(20, needZip64Size ? 0xffffffff : Number(entry.size), true);
      view.setUint32(24, needZip64Size ? 0xffffffff : Number(entry.size), true);
      view.setUint16(28, entry.nameBytes.byteLength, true);
      view.setUint16(30, extra.byteLength, true);
      view.setUint16(32, 0, true); // File comment length
      view.setUint16(34, 0, true); // Disk number start
      view.setUint16(36, 0, true); // Internal file attributes
      view.setUint32(38, 0o100644 << 16, true); // External file attributes (regular file rw-r--r--)
      view.setUint32(42, needZip64Offset ? 0xffffffff : Number(entry.localHeaderOffset), true);
      cdh.set(entry.nameBytes, 46);
      if (extra.byteLength > 0) {
        cdh.set(extra, 46 + entry.nameBytes.byteLength);
      }

      await this._emit(cdh);
    }

    const cdSize = this._bytesWritten - cdStartOffset;
    const entryCount = BigInt(this._entries.length);
    const needZip64Eocd =
      this._forceZip64 ||
      this._entries.length >= ZIP64_LIMIT_16 ||
      cdSize >= ZIP64_LIMIT_32 ||
      cdStartOffset >= ZIP64_LIMIT_32;

    if (needZip64Eocd) {
      const zip64EocdOffset = this._bytesWritten;

      // ZIP64 End of Central Directory Record (56 bytes)
      const z64 = new Uint8Array(56);
      const zv = new DataView(z64.buffer);
      zv.setUint32(0, SIG_ZIP64_EOCD, true);
      zv.setBigUint64(4, 44n, true); // Size of remaining record
      zv.setUint16(12, (3 << 8) | 45, true); // Version made by
      zv.setUint16(14, 45, true); // Version needed
      zv.setUint32(16, 0, true); // Disk number
      zv.setUint32(20, 0, true); // Disk with CD
      zv.setBigUint64(24, entryCount, true);
      zv.setBigUint64(32, entryCount, true);
      zv.setBigUint64(40, cdSize, true);
      zv.setBigUint64(48, cdStartOffset, true);
      await this._emit(z64);

      // ZIP64 End of Central Directory Locator (20 bytes)
      const loc = new Uint8Array(20);
      const lv = new DataView(loc.buffer);
      lv.setUint32(0, SIG_ZIP64_EOCD_LOCATOR, true);
      lv.setUint32(4, 0, true); // Disk with ZIP64 EOCD
      lv.setBigUint64(8, zip64EocdOffset, true);
      lv.setUint32(16, 1, true); // Total disks
      await this._emit(loc);
    }

    // Standard End of Central Directory Record (22 bytes)
    const eocd = new Uint8Array(22);
    const ev = new DataView(eocd.buffer);
    ev.setUint32(0, SIG_EOCD, true);
    ev.setUint16(4, 0, true); // Disk number
    ev.setUint16(6, 0, true); // Disk with CD
    ev.setUint16(8, this._entries.length >= ZIP64_LIMIT_16 ? 0xffff : this._entries.length, true);
    ev.setUint16(10, this._entries.length >= ZIP64_LIMIT_16 ? 0xffff : this._entries.length, true);
    ev.setUint32(12, cdSize >= ZIP64_LIMIT_32 ? 0xffffffff : Number(cdSize), true);
    ev.setUint32(16, cdStartOffset >= ZIP64_LIMIT_32 ? 0xffffffff : Number(cdStartOffset), true);
    ev.setUint16(20, 0, true); // Comment length
    await this._emit(eocd);

    return {
      totalBytesWritten: this._bytesWritten,
      fileCount: this._entries.length,
    };
  }
}
