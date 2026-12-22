// Minimal WASI preview1 host for the scratch2lua engine compiled to wasm32-wasi.
// File I/O is backed by an in-memory virtual filesystem populated from the
// decompiled project's files, so the engine sees the same project.lua /
// stdlib/ layout it reads on native.

const ERRNO = {
  SUCCESS: 0,
  ACCES: 2,
  BADF: 8,
  EXIST: 20,
  FAULT: 21,
  INVAL: 28,
  IO: 29,
  ISDIR: 31,
  NAMETOOLONG: 37,
  NOENT: 44,
  NOMEM: 48,
  NOSPC: 51,
  NOSYS: 52,
  NOTDIR: 54,
  NOTEMPTY: 55,
  NOTSUP: 58,
  ROFS: 69,
  SPIPE: 70,
  NOTCAPABLE: 76
};

// WASI clock ids.
const CLOCK_REALTIME = 0;
const CLOCK_MONOTONIC = 1;
const CLOCK_PROCESS_CPUTIME_ID = 2;
const CLOCK_THREAD_CPUTIME_ID = 3;

// WASI oflags / fdflags / fstflags.
const OFLAGS_CREAT = 1;
const OFLAGS_DIRECTORY = 2;
const OFLAGS_EXCL = 4;
const OFLAGS_TRUNC = 8;
const FDFLAGS_APPEND = 1;

const FILETYPE_UNKNOWN = 0;
const FILETYPE_CHARACTER_DEVICE = 2;
const FILETYPE_DIRECTORY = 3;
const FILETYPE_REGULAR_FILE = 4;

// Rights bits (only the ones wasi-libc consults matter here, but the whole
// regular-file / directory sets are cheap to provide).
const R = (bit) => 1n << BigInt(bit);
const RIGHT = {
  FD_DATASYNC: R(0),
  FD_READ: R(1),
  FD_SEEK: R(2),
  FD_FDSTAT_SET_FLAGS: R(3),
  FD_SYNC: R(4),
  FD_TELL: R(5),
  FD_WRITE: R(6),
  FD_ADVISE: R(7),
  FD_ALLOCATE: R(8),
  FD_READDIR: R(9),
  FD_FILESTAT_GET: R(21),
  FD_FILESTAT_SET_SIZE: R(22),
  FD_FILESTAT_SET_TIMES: R(23),
  PATH_CREATE_DIRECTORY: R(26),
  PATH_CREATE_FILE: R(27),
  PATH_LINK_SOURCE: R(28),
  PATH_LINK_TARGET: R(29),
  PATH_OPEN: R(30),
  PATH_READLINK: R(31),
  PATH_RENAME_SOURCE: R(32),
  PATH_RENAME_TARGET: R(33),
  PATH_FILESTAT_GET: R(34),
  PATH_FILESTAT_SET_SIZE: R(35),
  PATH_FILESTAT_SET_TIMES: R(36),
  PATH_SYMLINK: R(37),
  PATH_REMOVE_DIRECTORY: R(38),
  PATH_UNLINK_FILE: R(39)
};

const FILE_RIGHTS =
  RIGHT.FD_DATASYNC | RIGHT.FD_READ | RIGHT.FD_SEEK | RIGHT.FD_FDSTAT_SET_FLAGS |
  RIGHT.FD_SYNC | RIGHT.FD_TELL | RIGHT.FD_WRITE | RIGHT.FD_ADVISE | RIGHT.FD_ALLOCATE |
  RIGHT.FD_FILESTAT_GET | RIGHT.FD_FILESTAT_SET_SIZE | RIGHT.FD_FILESTAT_SET_TIMES |
  RIGHT.PATH_OPEN | RIGHT.PATH_CREATE_FILE | RIGHT.PATH_UNLINK_FILE | RIGHT.PATH_RENAME_SOURCE |
  RIGHT.PATH_RENAME_TARGET | RIGHT.PATH_FILESTAT_GET | RIGHT.PATH_FILESTAT_SET_TIMES;

const DIR_RIGHTS =
  RIGHT.FD_READDIR | RIGHT.FD_FDSTAT_SET_FLAGS | RIGHT.FD_SYNC | RIGHT.FD_DATASYNC |
  RIGHT.FD_ADVISE | RIGHT.FD_FILESTAT_GET | RIGHT.FD_FILESTAT_SET_TIMES |
  RIGHT.PATH_CREATE_DIRECTORY | RIGHT.PATH_CREATE_FILE | RIGHT.PATH_LINK_SOURCE |
  RIGHT.PATH_LINK_TARGET | RIGHT.PATH_OPEN | RIGHT.PATH_READLINK | RIGHT.PATH_RENAME_SOURCE |
  RIGHT.PATH_RENAME_TARGET | RIGHT.PATH_FILESTAT_GET | RIGHT.PATH_FILESTAT_SET_SIZE |
  RIGHT.PATH_FILESTAT_SET_TIMES | RIGHT.PATH_SYMLINK | RIGHT.PATH_REMOVE_DIRECTORY |
  RIGHT.PATH_UNLINK_FILE;

const STDIO_READ_RIGHTS = RIGHT.FD_READ | RIGHT.FD_FDSTAT_SET_FLAGS | RIGHT.FD_FILESTAT_GET;
const STDIO_WRITE_RIGHTS = RIGHT.FD_WRITE | RIGHT.FD_FDSTAT_SET_FLAGS | RIGHT.FD_FILESTAT_GET;

export class WasiExit extends Error {
  constructor(code) {
    super(`wasi proc_exit(${code})`);
    this.name = 'WasiExit';
    this.code = code;
  }
}

class Memory {
  constructor(memory) {
    this.memory = memory;
    this.buffer = null;
    this.u8 = null;
    this.dv = null;
    this.sync();
  }

  sync() {
    const buffer = this.memory.buffer;
    if (buffer !== this.buffer) {
      this.buffer = buffer;
      this.u8 = new Uint8Array(buffer);
      this.dv = new DataView(buffer);
    }
  }

  readString(ptr, len) {
    this.sync();
    return new TextDecoder().decode(this.u8.subarray(ptr, ptr + len));
  }

  readBytes(ptr, len) {
    this.sync();
    return this.u8.slice(ptr, ptr + len);
  }

  writeBytes(ptr, bytes) {
    this.sync();
    this.u8.set(bytes, ptr);
    return bytes.length;
  }

  readU8(ptr) {
    this.sync();
    return this.dv.getUint8(ptr);
  }

  readU16(ptr) {
    this.sync();
    return this.dv.getUint16(ptr, true);
  }

  readU32(ptr) {
    this.sync();
    return this.dv.getUint32(ptr, true);
  }

  readI32(ptr) {
    this.sync();
    return this.dv.getInt32(ptr, true);
  }

  readU64(ptr) {
    this.sync();
    return this.dv.getBigUint64(ptr, true);
  }

  readI64(ptr) {
    this.sync();
    return this.dv.getBigInt64(ptr, true);
  }

  writeU8(ptr, value) {
    this.sync();
    this.dv.setUint8(ptr, value & 0xff);
  }

  writeU16(ptr, value) {
    this.sync();
    this.dv.setUint16(ptr, value & 0xffff, true);
  }

  writeU32(ptr, value) {
    this.sync();
    this.dv.setUint32(ptr, value >>> 0, true);
  }

  writeI32(ptr, value) {
    this.sync();
    this.dv.setInt32(ptr, value | 0, true);
  }

  writeU64(ptr, value) {
    this.sync();
    this.dv.setBigUint64(ptr, BigInt(value) & 0xffffffffffffffffn, true);
  }

  writeI64(ptr, value) {
    this.sync();
    this.dv.setBigInt64(ptr, BigInt(value), true);
  }

  zero(ptr, len) {
    this.sync();
    this.u8.fill(0, ptr, ptr + len);
  }
}

function normalizePath(path) {
  const parts = [];
  for (const segment of path.split('/')) {
    if (segment === '' || segment === '.') continue;
    if (segment === '..') {
      if (parts.length > 0) parts.pop();
      continue;
    }
    parts.push(segment);
  }
  return '/' + parts.join('/');
}

function parentPath(path) {
  const i = path.lastIndexOf('/');
  return i <= 0 ? '/' : path.slice(0, i);
}

function encodeUtf8(text) {
  return new TextEncoder().encode(text);
}

/**
 * In-memory WASI preview1 implementation.
 *
 * `files` is a Map<string, Uint8Array> of absolute virtual paths. The engine
 * runs with project_dir "/project"; callers populate "/project/..." with the
 * decompiled project's files.
 */
export class WasiVfs {
  constructor(options = {}) {
    this.files = new Map();
    this.dirs = new Set(['/']);
    this.fds = new Map();
    this.mem = null;
    this.nextFd = 4;
    this.env = { ...(options.env || {}) };
    this.args = options.args ? [...options.args] : ['s2l'];
    this.stdout = '';
    this.stderr = '';
    this.captureOutput = options.captureOutput === true;
    this.onWrite = options.onWrite || null;
    // The realtime clock reads the host clock by default, which is what a
    // project reading `current ()` or `days since 2000` sees natively.  Pass
    // `clock: 'fixed'` (or a { seconds } object) to pin it for tests.
    this.fixedClockNs = options.clock === 'fixed'
      ? 1577836800n * 1000000000n
      : (options.clock && typeof options.clock.seconds === 'number'
        ? BigInt(Math.round(options.clock.seconds)) * 1000000000n
        : null);
    this.randomState = 0x12345678;
    this.setupStandardFds();
  }

  setupStandardFds() {
    this.fds.set(0, { kind: 'stdin', filetype: FILETYPE_CHARACTER_DEVICE, rightsBase: STDIO_READ_RIGHTS, rightsInheriting: 0n });
    this.fds.set(1, { kind: 'stdout', filetype: FILETYPE_CHARACTER_DEVICE, rightsBase: STDIO_WRITE_RIGHTS, rightsInheriting: 0n });
    this.fds.set(2, { kind: 'stderr', filetype: FILETYPE_CHARACTER_DEVICE, rightsBase: STDIO_WRITE_RIGHTS, rightsInheriting: 0n });
    // Preopen "/" as fd 3 so wasi-libc can resolve every absolute virtual path.
    this.fds.set(3, { kind: 'dir', path: '/', filetype: FILETYPE_DIRECTORY, rightsBase: DIR_RIGHTS, rightsInheriting: DIR_RIGHTS });
  }

  attachMemory(memory) {
    this.mem = new Memory(memory);
    return this;
  }

  // ---- virtual filesystem helpers ----

  addDirectory(path) {
    let p = normalizePath(path);
    while (p !== '/') {
      this.dirs.add(p);
      p = parentPath(p);
    }
    this.dirs.add('/');
  }

  addFile(path, data) {
    const p = normalizePath(path);
    const bytes = typeof data === 'string' ? encodeUtf8(data) : data instanceof Uint8Array ? data : new Uint8Array(data);
    this.files.set(p, bytes);
    let dir = parentPath(p);
    while (dir !== '/') {
      this.dirs.add(dir);
      dir = parentPath(dir);
    }
    this.dirs.add('/');
    return p;
  }

  addFiles(files) {
    if (files == null) return;
    const entries = files instanceof Map ? files.entries() : Object.entries(files);
    for (const [name, data] of entries) {
      if (typeof name !== 'string' || name === '') continue;
      const path = name.startsWith('/') ? normalizePath(name) : normalizePath('/project/' + name);
      if (data === null || data === undefined) {
        this.addDirectory(path);
      } else {
        this.addFile(path, data);
      }
    }
  }

  isDirectory(path) {
    return this.dirs.has(path) || path === '/';
  }

  exists(path) {
    return this.files.has(path) || this.isDirectory(path);
  }

  resolve(fd, path) {
    if (path.startsWith('/')) return normalizePath(path);
    const base = fd && fd.path ? fd.path : '/';
    return normalizePath(base === '/' ? '/' + path : base + '/' + path);
  }

  checkParentExists(path) {
    const parent = parentPath(path);
    return this.dirs.has(parent) || parent === '/';
  }

  // ---- WASI imports ----

  imports() {
    const vfs = this;
    return {
      args_get(argv, argvBuf) {
        let cursor = argvBuf;
        vfs.args.forEach((arg, i) => {
          const bytes = encodeUtf8(arg + '\0');
          vfs.mem.writeU32(argv + i * 4, cursor);
          vfs.mem.writeBytes(cursor, bytes);
          cursor += bytes.length;
        });
        return ERRNO.SUCCESS;
      },
      args_sizes_get(argcPtr, argvBufSizePtr) {
        const bytes = vfs.args.reduce((sum, arg) => sum + encodeUtf8(arg).length + 1, 0);
        vfs.mem.writeU32(argcPtr, vfs.args.length);
        vfs.mem.writeU32(argvBufSizePtr, bytes);
        return ERRNO.SUCCESS;
      },
      environ_get(environ, environBuf) {
        const entries = Object.entries(vfs.env);
        let cursor = environBuf;
        entries.forEach(([key, value], i) => {
          const bytes = encodeUtf8(`${key}=${value}\0`);
          vfs.mem.writeU32(environ + i * 4, cursor);
          vfs.mem.writeBytes(cursor, bytes);
          cursor += bytes.length;
        });
        return ERRNO.SUCCESS;
      },
      environ_sizes_get(countPtr, bufSizePtr) {
        const entries = Object.entries(vfs.env);
        const bytes = entries.reduce((sum, [key, value]) => sum + encodeUtf8(`${key}=${value}`).length + 1, 0);
        vfs.mem.writeU32(countPtr, entries.length);
        vfs.mem.writeU32(bufSizePtr, bytes);
        return ERRNO.SUCCESS;
      },
      clock_res_get(id, resPtr) {
        vfs.mem.writeU64(resPtr, 1000n);
        return ERRNO.SUCCESS;
      },
      clock_time_get(id, precision, timePtr) {
        if (id === CLOCK_REALTIME) {
          const ns = vfs.fixedClockNs !== null
            ? vfs.fixedClockNs
            : BigInt(Date.now()) * 1000000n;
          vfs.mem.writeU64(timePtr, ns);
        } else if (id === CLOCK_MONOTONIC || id === CLOCK_PROCESS_CPUTIME_ID || id === CLOCK_THREAD_CPUTIME_ID) {
          const now = (typeof performance !== 'undefined' && performance.now) ? performance.now() : Date.now();
          vfs.mem.writeU64(timePtr, BigInt(Math.round(now * 1e6)));
        } else {
          return ERRNO.INVAL;
        }
        return ERRNO.SUCCESS;
      },
      random_get(bufPtr, bufLen) {
        const out = new Uint8Array(bufLen);
        let x = vfs.randomState >>> 0;
        for (let i = 0; i < bufLen; i++) {
          x ^= x << 13; x >>>= 0;
          x ^= x >>> 17;
          x ^= x << 5; x >>>= 0;
          out[i] = x & 0xff;
        }
        vfs.randomState = x >>> 0;
        vfs.mem.writeBytes(bufPtr, out);
        return ERRNO.SUCCESS;
      },
      sched_yield() {
        return ERRNO.SUCCESS;
      },
      proc_exit(code) {
        throw new WasiExit(code);
      },
      proc_raise() {
        return ERRNO.NOSYS;
      },

      fd_close(fd) {
        if (!vfs.fds.has(fd)) return ERRNO.BADF;
        if (fd <= 2) return ERRNO.SUCCESS;
        vfs.fds.delete(fd);
        return ERRNO.SUCCESS;
      },
      fd_renumber(from, to) {
        const entry = vfs.fds.get(from);
        if (!entry) return ERRNO.BADF;
        if (from === to) return ERRNO.SUCCESS;
        vfs.fds.delete(to);
        vfs.fds.set(to, entry);
        vfs.fds.delete(from);
        return ERRNO.SUCCESS;
      },
      fd_fdstat_get(fd, statPtr) {
        const entry = vfs.fds.get(fd);
        if (!entry) return ERRNO.BADF;
        vfs.mem.zero(statPtr, 24);
        vfs.mem.writeU8(statPtr + 0, entry.filetype);
        vfs.mem.writeU16(statPtr + 2, entry.append ? FDFLAGS_APPEND : 0);
        vfs.mem.writeU64(statPtr + 8, entry.rightsBase);
        vfs.mem.writeU64(statPtr + 16, entry.rightsInheriting);
        return ERRNO.SUCCESS;
      },
      fd_fdstat_set_flags(fd, flags) {
        const entry = vfs.fds.get(fd);
        if (!entry) return ERRNO.BADF;
        entry.append = (flags & FDFLAGS_APPEND) !== 0;
        return ERRNO.SUCCESS;
      },
      fd_fdstat_set_rights(fd, base, inheriting) {
        const entry = vfs.fds.get(fd);
        if (!entry) return ERRNO.BADF;
        entry.rightsBase = base;
        entry.rightsInheriting = inheriting;
        return ERRNO.SUCCESS;
      },
      fd_prestat_get(fd, bufPtr) {
        const entry = vfs.fds.get(fd);
        if (!entry || entry.kind !== 'dir' || fd !== 3) return ERRNO.BADF;
        vfs.mem.zero(bufPtr, 8);
        vfs.mem.writeU8(bufPtr, 0);
        vfs.mem.writeU32(bufPtr + 4, 1);
        return ERRNO.SUCCESS;
      },
      fd_prestat_dir_name(fd, pathPtr, pathLen) {
        const entry = vfs.fds.get(fd);
        if (!entry || entry.kind !== 'dir' || fd !== 3) return ERRNO.BADF;
        if (pathLen < 1) return ERRNO.INVAL;
        vfs.mem.writeBytes(pathPtr, encodeUtf8('/'));
        return ERRNO.SUCCESS;
      },
      fd_read(fd, iovsPtr, iovsLen, nreadPtr) {
        const entry = vfs.fds.get(fd);
        if (!entry) return ERRNO.BADF;
        if (entry.kind === 'stdin') {
          vfs.mem.writeU32(nreadPtr, 0);
          return ERRNO.SUCCESS;
        }
        if (entry.kind !== 'file') return entry.kind === 'dir' ? ERRNO.ISDIR : ERRNO.BADF;
        const data = vfs.files.get(entry.path) || new Uint8Array(0);
        let total = 0;
        for (let i = 0; i < iovsLen; i++) {
          const ptr = vfs.mem.readU32(iovsPtr + i * 8);
          const len = vfs.mem.readU32(iovsPtr + i * 8 + 4);
          if (len === 0) continue;
          if (entry.pos >= data.length) break;
          const take = Math.min(len, data.length - entry.pos);
          vfs.mem.writeBytes(ptr, data.subarray(entry.pos, entry.pos + take));
          entry.pos += take;
          total += take;
          if (take < len) break;
        }
        vfs.mem.writeU32(nreadPtr, total);
        return ERRNO.SUCCESS;
      },
      fd_pread(fd, iovsPtr, iovsLen, offset, nreadPtr) {
        const entry = vfs.fds.get(fd);
        if (!entry || entry.kind !== 'file') return ERRNO.BADF;
        const saved = entry.pos;
        entry.pos = Number(offset);
        const rc = vfs.imports().fd_read(fd, iovsPtr, iovsLen, nreadPtr);
        entry.pos = saved;
        return rc;
      },
      fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
        const entry = vfs.fds.get(fd);
        if (!entry) return ERRNO.BADF;
        const chunks = [];
        let total = 0;
        for (let i = 0; i < iovsLen; i++) {
          const ptr = vfs.mem.readU32(iovsPtr + i * 8);
          const len = vfs.mem.readU32(iovsPtr + i * 8 + 4);
          if (len === 0) continue;
          chunks.push(vfs.mem.readBytes(ptr, len));
          total += len;
        }
        if (entry.kind === 'stdout' || entry.kind === 'stderr') {
          const joined = new Uint8Array(total);
          let at = 0;
          for (const chunk of chunks) { joined.set(chunk, at); at += chunk.length; }
          const text = new TextDecoder().decode(joined);
          if (entry.kind === 'stdout') vfs.stdout += text;
          else vfs.stderr += text;
          if (vfs.onWrite) vfs.onWrite(entry.kind, text);
          vfs.mem.writeU32(nwrittenPtr, total);
          return ERRNO.SUCCESS;
        }
        if (entry.kind !== 'file') return ERRNO.BADF;
        if (!entry.writable) return ERRNO.BADF;
        const payload = new Uint8Array(total);
        let off = 0;
        for (const chunk of chunks) { payload.set(chunk, off); off += chunk.length; }
        let data = vfs.files.get(entry.path) || new Uint8Array(0);
        if (entry.append) entry.pos = data.length;
        if (entry.pos < 0) entry.pos = 0;
        const end = entry.pos + payload.length;
        if (entry.pos > data.length) {
          const grown = new Uint8Array(end);
          grown.set(data, 0);
          data = grown;
        } else if (end > data.length) {
          const grown = new Uint8Array(end);
          grown.set(data, 0);
          data = grown;
        }
        data.set(payload, entry.pos);
        vfs.files.set(entry.path, data);
        entry.pos = end;
        vfs.mem.writeU32(nwrittenPtr, payload.length);
        return ERRNO.SUCCESS;
      },
      fd_pwrite(fd, iovsPtr, iovsLen, offset, nwrittenPtr) {
        const entry = vfs.fds.get(fd);
        if (!entry || entry.kind !== 'file') return ERRNO.BADF;
        const saved = entry.pos;
        entry.pos = Number(offset);
        const rc = vfs.imports().fd_write(fd, iovsPtr, iovsLen, nwrittenPtr);
        entry.pos = saved;
        return rc;
      },
      fd_seek(fd, offset, whence, newoffsetPtr) {
        const entry = vfs.fds.get(fd);
        if (!entry) return ERRNO.BADF;
        if (entry.kind !== 'file') return ERRNO.SPIPE;
        const data = vfs.files.get(entry.path) || new Uint8Array(0);
        const base = whence === 0 ? 0 : whence === 1 ? entry.pos : data.length;
        const next = BigInt(base) + offset;
        if (next < 0n) return ERRNO.INVAL;
        entry.pos = Number(next);
        vfs.mem.writeU64(newoffsetPtr, next);
        return ERRNO.SUCCESS;
      },
      fd_tell(fd, offsetPtr) {
        const entry = vfs.fds.get(fd);
        if (!entry) return ERRNO.BADF;
        if (entry.kind !== 'file') return ERRNO.SPIPE;
        vfs.mem.writeU64(offsetPtr, BigInt(entry.pos));
        return ERRNO.SUCCESS;
      },
      fd_filestat_get(fd, bufPtr) {
        const entry = vfs.fds.get(fd);
        if (!entry) return ERRNO.BADF;
        let size = 0n;
        if (entry.kind === 'file') size = BigInt((vfs.files.get(entry.path) || new Uint8Array(0)).length);
        vfs.writeFilestat(bufPtr, entry.filetype, size);
        return ERRNO.SUCCESS;
      },
      fd_filestat_set_size(fd, size) {
        const entry = vfs.fds.get(fd);
        if (!entry || entry.kind !== 'file') return ERRNO.BADF;
        if (!entry.writable) return ERRNO.BADF;
        const data = vfs.files.get(entry.path) || new Uint8Array(0);
        const n = Number(size);
        const next = new Uint8Array(n);
        next.set(data.subarray(0, Math.min(data.length, n)), 0);
        vfs.files.set(entry.path, next);
        return ERRNO.SUCCESS;
      },
      fd_filestat_set_times() { return ERRNO.SUCCESS; },
      fd_datasync() { return ERRNO.SUCCESS; },
      fd_sync() { return ERRNO.SUCCESS; },
      fd_advise() { return ERRNO.SUCCESS; },
      fd_allocate() { return ERRNO.NOSYS; },
      fd_readdir(fd, bufPtr, bufLen, cookie, bufusedPtr) {
        const entry = vfs.fds.get(fd);
        if (!entry || entry.kind !== 'dir') return ERRNO.BADF;
        const dir = entry.path;
        const names = [];
        for (const path of vfs.files.keys()) {
          if (parentPath(path) === dir) names.push(path.slice(path.lastIndexOf('/') + 1));
        }
        for (const d of vfs.dirs) {
          if (d !== '/' && parentPath(d) === dir) names.push(d.slice(d.lastIndexOf('/') + 1));
        }
        names.sort();
        const unique = [...new Set(names)];
        let offset = Number(cookie);
        let used = 0;
        for (; offset < unique.length; offset++) {
          const name = unique[offset];
          const bytes = encodeUtf8(name);
          const direntSize = 24 + bytes.length;
          if (used + direntSize > bufLen) break;
          vfs.mem.writeU64(bufPtr + used, BigInt(offset + 1));
          vfs.mem.writeU64(bufPtr + used + 8, 0n);
          vfs.mem.writeU32(bufPtr + used + 16, bytes.length);
          vfs.mem.writeU8(bufPtr + used + 20, vfs.files.has(normalizePath(dir === '/' ? '/' + name : dir + '/' + name)) ? FILETYPE_REGULAR_FILE : FILETYPE_DIRECTORY);
          vfs.mem.writeBytes(bufPtr + used + 24, bytes);
          used += direntSize;
        }
        vfs.mem.writeU32(bufusedPtr, used);
        return ERRNO.SUCCESS;
      },
      path_open(dirfd, dirflags, pathPtr, pathLen, oflags, rightsBase, rightsInheriting, fdflags, openedFdPtr) {
        const dirEntry = vfs.fds.get(dirfd);
        if (!dirEntry || dirEntry.kind !== 'dir') return ERRNO.BADF;
        const rawPath = vfs.mem.readString(pathPtr, pathLen);
        const path = vfs.resolve(dirEntry, rawPath);
        const isDir = vfs.isDirectory(path);
        const exists = vfs.files.has(path) || isDir;
        if (oflags & OFLAGS_DIRECTORY) {
          if (!isDir) return ERRNO.NOTDIR;
          const fd = vfs.nextFd++;
          vfs.fds.set(fd, { kind: 'dir', path, filetype: FILETYPE_DIRECTORY, rightsBase: rightsBase || DIR_RIGHTS, rightsInheriting: rightsInheriting || DIR_RIGHTS });
          vfs.mem.writeU32(openedFdPtr, fd);
          return ERRNO.SUCCESS;
        }
        if (isDir) return ERRNO.ISDIR;
        if (!exists) {
          if (!(oflags & OFLAGS_CREAT)) return ERRNO.NOENT;
          if (!vfs.checkParentExists(path)) return ERRNO.NOENT;
          vfs.files.set(path, new Uint8Array(0));
        } else if ((oflags & OFLAGS_CREAT) && (oflags & OFLAGS_EXCL)) {
          return ERRNO.EXIST;
        }
        const wantsWrite = ((rightsBase & RIGHT.FD_WRITE) !== 0n) ||
          (oflags & (OFLAGS_CREAT | OFLAGS_TRUNC)) !== 0;
        if ((oflags & OFLAGS_TRUNC) !== 0) {
          vfs.files.set(path, new Uint8Array(0));
        }
        const fd = vfs.nextFd++;
        vfs.fds.set(fd, {
          kind: 'file',
          path,
          filetype: FILETYPE_REGULAR_FILE,
          pos: 0,
          writable: wantsWrite,
          append: (fdflags & FDFLAGS_APPEND) !== 0,
          rightsBase: rightsBase || FILE_RIGHTS,
          rightsInheriting: rightsInheriting || 0n
        });
        vfs.mem.writeU32(openedFdPtr, fd);
        return ERRNO.SUCCESS;
      },
      path_filestat_get(dirfd, flags, pathPtr, pathLen, bufPtr) {
        const dirEntry = vfs.fds.get(dirfd);
        if (!dirEntry || dirEntry.kind !== 'dir') return ERRNO.BADF;
        const path = vfs.resolve(dirEntry, vfs.mem.readString(pathPtr, pathLen));
        if (vfs.files.has(path)) {
          vfs.writeFilestat(bufPtr, FILETYPE_REGULAR_FILE, BigInt(vfs.files.get(path).length));
          return ERRNO.SUCCESS;
        }
        if (vfs.isDirectory(path)) {
          vfs.writeFilestat(bufPtr, FILETYPE_DIRECTORY, 0n);
          return ERRNO.SUCCESS;
        }
        return ERRNO.NOENT;
      },
      path_filestat_set_times() { return ERRNO.SUCCESS; },
      path_create_directory(dirfd, pathPtr, pathLen) {
        const dirEntry = vfs.fds.get(dirfd);
        if (!dirEntry || dirEntry.kind !== 'dir') return ERRNO.BADF;
        const path = vfs.resolve(dirEntry, vfs.mem.readString(pathPtr, pathLen));
        vfs.addDirectory(path);
        return ERRNO.SUCCESS;
      },
      path_remove_directory(dirfd, pathPtr, pathLen) {
        const dirEntry = vfs.fds.get(dirfd);
        if (!dirEntry || dirEntry.kind !== 'dir') return ERRNO.BADF;
        const path = vfs.resolve(dirEntry, vfs.mem.readString(pathPtr, pathLen));
        for (const file of vfs.files.keys()) {
          if (file.startsWith(path + '/')) return ERRNO.NOTEMPTY;
        }
        vfs.dirs.delete(path);
        return ERRNO.SUCCESS;
      },
      path_unlink_file(dirfd, pathPtr, pathLen) {
        const dirEntry = vfs.fds.get(dirfd);
        if (!dirEntry || dirEntry.kind !== 'dir') return ERRNO.BADF;
        const path = vfs.resolve(dirEntry, vfs.mem.readString(pathPtr, pathLen));
        if (!vfs.files.has(path)) return vfs.isDirectory(path) ? ERRNO.ISDIR : ERRNO.NOENT;
        vfs.files.delete(path);
        return ERRNO.SUCCESS;
      },
      path_rename(oldFd, oldPathPtr, oldPathLen, newFd, newPathPtr, newPathLen) {
        const oldDir = vfs.fds.get(oldFd);
        const newDir = vfs.fds.get(newFd);
        if (!oldDir || oldDir.kind !== 'dir' || !newDir || newDir.kind !== 'dir') return ERRNO.BADF;
        const from = vfs.resolve(oldDir, vfs.mem.readString(oldPathPtr, oldPathLen));
        const to = vfs.resolve(newDir, vfs.mem.readString(newPathPtr, newPathLen));
        if (!vfs.files.has(from)) return ERRNO.NOENT;
        vfs.files.set(to, vfs.files.get(from));
        vfs.files.delete(from);
        let dir = parentPath(to);
        while (dir !== '/') { vfs.dirs.add(dir); dir = parentPath(dir); }
        return ERRNO.SUCCESS;
      },
      path_link() { return ERRNO.NOSYS; },
      path_symlink() { return ERRNO.NOSYS; },
      path_readlink() { return ERRNO.INVAL; },
      poll_oneoff() { return ERRNO.NOSYS; }
    };
  }

  writeFilestat(ptr, filetype, size) {
    this.mem.zero(ptr, 64);
    this.mem.writeU64(ptr + 0, 0n);          // dev
    this.mem.writeU64(ptr + 8, 0n);          // ino
    this.mem.writeU8(ptr + 16, filetype);    // filetype
    this.mem.writeU64(ptr + 24, 1n);         // nlink
    this.mem.writeU64(ptr + 32, size);       // size
    this.mem.writeU64(ptr + 40, 0n);         // atim
    this.mem.writeU64(ptr + 48, 0n);         // mtim
    this.mem.writeU64(ptr + 56, 0n);         // ctim
  }
}
