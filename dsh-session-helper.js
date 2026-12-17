'use strict';

/*
 * DSH session pick-and-move helper.
 * - No external dependencies; uses the Node.js runtime bundled with DSH.
 * - Requires Node with zlib.zstdCompressSync / zstdDecompressSync (DSH 0.3.x runtime).
 * - Results are written as UTF-8 JSON to --result-file so Windows PowerShell 5.1
 *   does not have to decode a non-ASCII native stdout stream.
 */

const fs = require('node:fs');
const path = require('node:path');
const zlib = require('node:zlib');
const crypto = require('node:crypto');
const os = require('node:os');

const BUNDLE_FORMAT = 'dsh-session-bundle';
const SESSION_FORMAT_VERSION = 4;
const ZSTD_MAGIC = 0xfd2fb528;

function nowIso() { return new Date().toISOString(); }
function localStamp() {
  const d = new Date();
  const p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
}
function sha256Hex(buf) { return crypto.createHash('sha256').update(buf).digest('hex'); }
function sleepMs(ms) { return new Promise((resolve) => setTimeout(resolve, ms)); }

function parseArgs(argv) {
  const command = argv[0];
  const opts = {};
  for (let i = 1; i < argv.length; i++) {
    const arg = argv[i];
    if (!arg.startsWith('--')) continue;
    const key = arg.slice(2);
    if (key === 'overwrite' || key === 'no-backup' || key === 'include-subagents' || key === 'copy' || key === 'apply' || key === 'dry-run') {
      opts[key] = true;
      continue;
    }
    const eq = key.indexOf('=');
    if (eq >= 0) {
      opts[key.slice(0, eq)] = key.slice(eq + 1);
    } else if (i + 1 < argv.length) {
      opts[key] = argv[++i];
    } else {
      opts[key] = '';
    }
  }
  return { command, opts };
}

function fail(message) { throw new Error(message); }

function writeResult(resultFile, obj) {
  const text = JSON.stringify(obj, null, 2) + '\n';
  if (resultFile) {
    fs.mkdirSync(path.dirname(path.resolve(resultFile)), { recursive: true });
    fs.writeFileSync(resultFile, text, 'utf8');
  } else {
    process.stdout.write(text);
  }
}

// ---------------------------------------------------------------------------
// Path encoding copied from @deepseek-ai/dsh-session-persistence-jsonl format.ts
// ---------------------------------------------------------------------------

function encodeSegment(raw) {
  if (raw.length === 0) fail('empty path segment');
  if (raw === '.') return '~002E';
  if (raw === '..') return '~002E~002E';
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    const ch = String.fromCharCode(code);
    if (ch !== '~' && /^[A-Za-z0-9._-]$/.test(ch)) out += ch;
    else out += '~' + code.toString(16).toUpperCase().padStart(4, '0');
  }
  return out;
}

function projectKey(cwd) {
  if (typeof cwd !== 'string' || cwd.length === 0) fail('session cwd is empty');
  let readable = '';
  let separatorRun = false;
  for (let i = 0; i < cwd.length; i++) {
    const code = cwd.charCodeAt(i);
    const ch = String.fromCharCode(code);
    if (ch === '/' || ch === '\\' || ch === ':') {
      if (!separatorRun) readable += '-';
      separatorRun = true;
    } else if (ch !== '~' && /^[A-Za-z0-9._-]$/.test(ch)) {
      readable += ch;
      separatorRun = false;
    } else {
      readable += '~' + code.toString(16).toUpperCase().padStart(4, '0');
      separatorRun = false;
    }
  }
  const slug = readable.replace(/^-+/, '') || 'root';
  return `--${slug.slice(0, 251)}--`;
}

function sessionDirFor(root, cwd, id) {
  return path.join(root, projectKey(cwd), encodeSegment(String(id)));
}

// ---------------------------------------------------------------------------
// zstd frame scanner + session log reading
// ---------------------------------------------------------------------------

function isZstdBuffer(buf) {
  return buf.length >= 4 && buf.readUInt32LE(0) === ZSTD_MAGIC;
}

function scanZstdFrames(buf) {
  const frames = [];
  let pos = 0;
  while (pos < buf.length) {
    const start = pos;
    if (pos + 4 > buf.length || buf.readUInt32LE(pos) !== ZSTD_MAGIC) {
      fail(`invalid zstd frame at offset ${pos}`);
    }
    pos += 4;
    if (pos >= buf.length) fail('truncated zstd frame header');
    const fhd = buf[pos++];
    const fcsFlag = fhd >> 6;
    const single = (fhd >> 5) & 1;
    const checksum = (fhd >> 2) & 1;
    const dictFlag = fhd & 3;
    const dictSize = [0, 1, 2, 4][dictFlag];
    let fcsSize;
    if (fcsFlag === 0) fcsSize = single ? 1 : 0;
    else if (fcsFlag === 1) fcsSize = 2;
    else if (fcsFlag === 2) fcsSize = 4;
    else fcsSize = 8;
    if (!single) pos += 1;
    pos += dictSize;
    pos += fcsSize;
    if (pos > buf.length) fail('truncated zstd frame header fields');
    for (;;) {
      if (pos + 3 > buf.length) fail('truncated zstd block header');
      const bh = buf[pos] | (buf[pos + 1] << 8) | (buf[pos + 2] << 16);
      pos += 3;
      const last = bh & 1;
      const btype = (bh >> 1) & 3;
      const bsize = bh >> 3;
      if (btype === 0 || btype === 2) pos += bsize;
      else if (btype === 1) pos += 1;
      else fail('reserved zstd block type');
      if (last) break;
      if (pos > buf.length) fail('truncated zstd block');
    }
    if (checksum) pos += 4;
    if (pos > buf.length) fail('truncated zstd checksum');
    frames.push({ start, end: pos });
  }
  return frames;
}

function compressHeaderFrame(text) {
  const params = {};
  const checksum = zlib.constants && zlib.constants.ZSTD_c_checksumFlag;
  if (checksum !== undefined) params[checksum] = 1;
  return zlib.zstdCompressSync(Buffer.from(text, 'utf8'), { params });
}

function readHeaderOnly(file) {
  const buf = fs.readFileSync(file);
  let firstLine;
  if (isZstdBuffer(buf)) {
    const frames = scanZstdFrames(buf);
    if (frames.length === 0) fail('empty zstd session log: ' + file);
    const plain = zlib.zstdDecompressSync(buf.subarray(frames[0].start, frames[0].end)).toString('utf8');
    if (plain.length === 0 || plain.indexOf('\n') !== plain.length - 1) {
      fail('first zstd frame of session log is not exactly one header line: ' + file);
    }
    firstLine = plain.slice(0, -1);
  } else {
    const nl = buf.indexOf(0x0a);
    if (nl < 0) fail('session log has no header newline: ' + file);
    firstLine = buf.subarray(0, nl).toString('utf8');
  }
  let header;
  try { header = JSON.parse(firstLine); } catch { fail('session header is not JSON: ' + file); }
  if (!header || header.type !== 'session' || typeof header.id !== 'string' || header.id.length === 0) {
    fail('invalid session header: ' + file);
  }
  return header;
}

function decompressZstdAll(buf) {
  const frames = scanZstdFrames(buf);
  const parts = [];
  for (const f of frames) parts.push(zlib.zstdDecompressSync(buf.subarray(f.start, f.end)));
  return Buffer.concat(parts).toString('utf8');
}

function readLogText(file) {
  const buf = fs.readFileSync(file);
  if (isZstdBuffer(buf)) return decompressZstdAll(buf);
  return buf.toString('utf8');
}

function parseLogText(text, label) {
  const lines = text.split('\n');
  if (lines.length === 0 || lines[0].trim() === '') fail('empty session log: ' + label);
  let header;
  try { header = JSON.parse(lines[0]); } catch { fail('session header is not JSON: ' + label); }
  if (!header || header.type !== 'session' || typeof header.id !== 'string') {
    fail('invalid session header: ' + label);
  }
  const events = [];
  for (let i = 1; i < lines.length; i++) {
    const line = lines[i];
    if (line === '') continue;
    try { events.push(JSON.parse(line)); } catch { /* keep the raw log untouched; only skip for metadata scanning */ }
  }
  return { header, events };
}

function extractTitle(events) {
  let title;
  for (const ev of events) {
    if (ev && ev.type === 'session/title' && ev.data && typeof ev.data.title === 'string' && ev.data.title.trim()) {
      title = ev.data.title.trim();
    }
  }
  if (title) return title;
  const textParts = (content) => {
    if (!Array.isArray(content)) return [];
    return content.filter((p) => p && p.type === 'text' && typeof p.text === 'string')
      .map((p) => p.text.trim()).filter((s) => s.length > 0);
  };
  for (const ev of events) {
    if (!ev || !ev.data) continue;
    let candidates = [];
    if (ev.type === 'user/message') {
      candidates = textParts(ev.data.content);
      if (candidates.length === 0 && ev.data.message) candidates = textParts(ev.data.message.content);
    } else if (ev.type === 'agent/inbox/spliced' && Array.isArray(ev.data.inserted)) {
      for (const m of ev.data.inserted) {
        if (!m) continue;
        candidates = candidates.concat(textParts(m.content));
      }
    }
    for (const c of candidates) {
      const clean = c.replace(/\s+/g, ' ').trim();
      if (clean) return clean.length > 80 ? clean.slice(0, 80) + '…' : clean;
    }
  }
  return '(未命名会话)';
}

function lastEventTime(events, fallback) {
  let max = 0;
  for (const ev of events) {
    if (ev && typeof ev.time === 'number' && ev.time > max) max = ev.time;
  }
  return max > 0 ? max : fallback;
}

function walkFiles(dir, out) {
  let entries;
  try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
  for (const ent of entries) {
    const full = path.join(dir, ent.name);
    if (ent.isDirectory()) walkFiles(full, out);
    else if (ent.isFile()) out.push(full);
  }
}

function indexSessions(home) {
  const root = path.join(home, 'sessions');
  const files = [];
  walkFiles(root, files);
  const map = new Map();
  const unreadable = [];
  const logRe = /^session(?:\.v\d+)?\.jsonl(?:\.zstd)?$/;
  for (const file of files) {
    if (!logRe.test(path.basename(file))) continue;
    let header;
    try { header = readHeaderOnly(file); } catch (e) { unreadable.push({ file, error: e.message }); continue; }
    const id = header.id;
    const vm = /\.v(\d+)\./.exec(path.basename(file));
    const version = vm ? Number(vm[1]) : 1;
    const stat = fs.statSync(file);
    const candidate = { id, header, file, relFile: path.relative(home, file), sizeBytes: stat.size, mtimeMs: stat.mtimeMs, version, isZstd: file.toLowerCase().endsWith('.zstd') };
    const prev = map.get(id);
    if (!prev || candidate.version > prev.version || (candidate.version === prev.version && candidate.mtimeMs > prev.mtimeMs)) {
      map.set(id, candidate);
    }
  }
  return { map, unreadable };
}

function readWorkspaceJson(home) {
  const file = path.join(home, 'storages', 'workspace.json');
  if (!fs.existsSync(file)) {
    return { file, existed: false, data: { unit: { name: 'workspace', version: 2 }, global: { initialized: true, defaultWorkspaceId: '', workspaceIds: [], archivedSessionIds: [], pinnedSessionIds: [] }, tables: { workspaces: {} } } };
  }
  let data;
  try { data = JSON.parse(fs.readFileSync(file, 'utf8')); } catch (e) { fail('workspace.json 不是有效 JSON: ' + e.message); }
  if (!data || typeof data !== 'object') fail('workspace.json 内容无效');
  if (!data.tables || typeof data.tables !== 'object') data.tables = {};
  if (!data.tables.workspaces || typeof data.tables.workspaces !== 'object') data.tables.workspaces = {};
  if (!data.global || typeof data.global !== 'object') data.global = {};
  if (!Array.isArray(data.global.workspaceIds)) data.global.workspaceIds = [];
  if (!Array.isArray(data.global.archivedSessionIds)) data.global.archivedSessionIds = [];
  if (!Array.isArray(data.global.pinnedSessionIds)) data.global.pinnedSessionIds = [];
  return { file, existed: true, data };
}

function canonicalExisting(p) {
  try { return fs.realpathSync.native(p); } catch { return path.resolve(p); }
}

function samePath(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  return canonicalExisting(a).toLowerCase() === canonicalExisting(b).toLowerCase();
}

// ---------------------------------------------------------------------------
// Attachment discovery/copying
// ---------------------------------------------------------------------------

function hexOfAttachmentId(attachmentId) {
  const s = String(attachmentId || '');
  const m = /^sha256:([0-9a-fA-F]{64})$/.exec(s);
  if (!m) fail('unsupported attachmentId: ' + s);
  return m[1].toLowerCase();
}

function objectPath(home, kind, hex) {
  return path.join(home, 'attachments', 'v1', kind, hex.slice(0, 2), hex);
}

function fileAliasPath(home, hex, name) {
  return path.join(home, 'attachments', 'v1', 'files', hex.slice(0, 2), hex, name);
}

function collectAttachmentRefsFromContent(content, images, files, sessionId) {
  if (!Array.isArray(content)) return;
  for (const value of content) {
    if (!value || typeof value !== 'object' || Array.isArray(value)) continue;
    if (value.type === 'image' && value.attachment && typeof value.attachment === 'object') {
      const ref = value.attachment;
      const key = String(ref.attachmentId);
      if (!images.has(key)) images.set(key, { ref, sessions: new Set([sessionId]) });
      else images.get(key).sessions.add(sessionId);
    }
    if (value.type === 'file' && value.attachment && typeof value.attachment === 'object') {
      const ref = value.attachment;
      const key = String(ref.attachmentId) + '\u0000' + String(ref.name);
      if (!files.has(key)) files.set(key, { ref, sessions: new Set([sessionId]) });
      else files.get(key).sessions.add(sessionId);
    }
  }
}

function collectAttachmentRefsFromEvents(events, images, files, sessionId) {
  for (const event of events) {
    if (!event || typeof event !== 'object' || Array.isArray(event)) continue;
    const data = event.data;
    if (!data || typeof data !== 'object') continue;
    switch (event.type) {
      case 'user/message':
      case 'tool/ptc-dispatch':
        collectAttachmentRefsFromContent(data.content, images, files, sessionId);
        continue;
      case 'system/message':
      case 'developer/message':
      case 'tool/result':
      case 'team/message/queued':
        collectAttachmentRefsFromContent(data.message && data.message.content, images, files, sessionId);
        continue;
      case 'agent/inbox/spliced':
        if (Array.isArray(data.inserted)) {
          for (const message of data.inserted) {
            if (message && typeof message === 'object') collectAttachmentRefsFromContent(message.content, images, files, sessionId);
          }
        }
        continue;
      case 'compaction/summary':
        collectAttachmentRefsFromContent(data.summary, images, files, sessionId);
        collectAttachmentRefsFromContent(data.rawOutput, images, files, sessionId);
        continue;
      case 'assistant/message':
        collectAttachmentRefsFromContent(data.message && data.message.content, images, files, sessionId);
        break;
      case 'assistant/attempt':
        break;
      default:
        continue;
    }
    if (Array.isArray(data.stream)) {
      for (const record of data.stream) {
        if (record && record.type === 'chunk' && record.chunk && record.chunk.type === 'block-end') {
          collectAttachmentRefsFromContent([record.chunk.block], images, files, sessionId);
        }
      }
    }
  }
}

function copyFileChecked(src, dest, expectedHex, expectedBytes) {
  const buf = fs.readFileSync(src);
  const actual = sha256Hex(buf);
  if (expectedHex && actual !== expectedHex) fail(`附件哈希不匹配: ${src}`);
  if (typeof expectedBytes === 'number' && expectedBytes !== buf.length) fail(`附件大小不匹配: ${src}`);
  fs.mkdirSync(path.dirname(dest), { recursive: true });
  fs.writeFileSync(dest, buf);
  return buf.length;
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

function commandList(opts) {
  const home = path.resolve(opts['dsh-home'] || '');
  if (!opts['dsh-home'] || !fs.existsSync(home)) fail('DSH_HOME does not exist: ' + home);
  const idx = indexSessions(home);
  const ws = readWorkspaceJson(home);
  const wsList = [];
  for (const [id, rec] of Object.entries(ws.data.tables.workspaces)) {
    wsList.push({ id, path: rec.path, title: rec.title, sessionIds: Array.isArray(rec.sessionIds) ? rec.sessionIds : [] });
  }
  const findWorkspace = (sid) => {
    for (const [id, rec] of Object.entries(ws.data.tables.workspaces)) {
      if (Array.isArray(rec.sessionIds) && rec.sessionIds.includes(sid)) return { id, ...rec };
    }
    return null;
  };
  const archived = new Set(ws.data.global.archivedSessionIds || []);
  const pinned = new Set(ws.data.global.pinnedSessionIds || []);
  const sessions = [];
  let subagentCount = 0;
  for (const entry of idx.map.values()) {
    if (entry.header.origin === 'subagent') { subagentCount++; continue; }
    let text;
    try { text = readLogFileText(entry.file); } catch (e) { idx.unreadable.push({ file: entry.file, error: e.message }); continue; }
    let parsed;
    try { parsed = parseLogText(text, entry.file); } catch (e) { idx.unreadable.push({ file: entry.file, error: e.message }); continue; }
    const w = findWorkspace(entry.id);
    const updatedAt = lastEventTime(parsed.events, entry.header.createdAt || entry.mtimeMs);
    sessions.push({
      sessionId: entry.id,
      title: extractTitle(parsed.events),
      cwd: entry.header.cwd || '',
      workspaceId: w ? w.id : null,
      workspaceTitle: w ? (w.title || '') : '',
      workspacePath: w ? (w.path || '') : '',
      archived: archived.has(entry.id),
      pinned: pinned.has(entry.id),
      origin: entry.header.origin || null,
      parentSession: entry.header.parentSession || null,
      createdAt: entry.header.createdAt || 0,
      updatedAt,
      sizeBytes: entry.sizeBytes,
      sessionFile: entry.relFile,
    });
  }
  sessions.sort((a, b) => (b.updatedAt || 0) - (a.updatedAt || 0));
  writeResult(opts['result-file'], {
    ok: true,
    dshHome: home,
    generatedAt: nowIso(),
    workspaces: wsList,
    sessions,
    subagentCount,
    totalLogCount: idx.map.size,
    unreadable: idx.unreadable,
    sessionFormatVersion: SESSION_FORMAT_VERSION,
  });
}

function readLogFileText(file) {
  const buf = fs.readFileSync(file);
  if (isZstdBuffer(buf)) return decompressZstdAll(buf);
  return buf.toString('utf8');
}

function commandExport(opts) {
  const home = path.resolve(opts['dsh-home'] || '');
  if (!opts['dsh-home'] || !fs.existsSync(home)) fail('DSH_HOME does not exist: ' + home);
  const outDir = path.resolve(opts['out-dir'] || '');
  if (!opts['out-dir']) fail('--out-dir is required');
  const idsFile = opts['ids-file'];
  if (!idsFile || !fs.existsSync(idsFile)) fail('--ids-file is missing or does not exist');
  let roots;
  try {
    const raw = fs.readFileSync(idsFile, 'utf8').replace(/^\uFEFF/, '').trim();
    if (!raw) fail('no session ids supplied');
    if (raw.startsWith('[')) roots = JSON.parse(raw);
    else roots = raw.split(/\r?\n|\s*,\s*/).map((s) => s.trim()).filter(Boolean);
  } catch (e) { fail('failed to read ids file: ' + e.message); }
  roots = Array.from(new Set(roots.map(String).filter(Boolean)));
  if (roots.length === 0) fail('no session ids supplied');

  if (fs.existsSync(outDir)) {
    const entries = fs.readdirSync(outDir);
    if (entries.length > 0) fail('输出目录已存在且非空: ' + outDir);
  }
  const idx = indexSessions(home);
  for (const id of roots) if (!idx.map.has(id)) fail('找不到会话: ' + id);

  const children = new Map();
  for (const entry of idx.map.values()) {
    const h = entry.header;
    if (h.origin === 'subagent' && typeof h.parentSession === 'string') {
      if (!children.has(h.parentSession)) children.set(h.parentSession, []);
      children.get(h.parentSession).push(entry);
    }
  }
  const included = new Map();
  const queue = [];
  for (const id of roots) {
    const ent = idx.map.get(id);
    included.set(id, { entry: ent, isRoot: true });
    queue.push(ent);
  }
  while (queue.length > 0) {
    const cur = queue.shift();
    for (const child of (children.get(cur.id) || [])) {
      if (included.has(child.id)) continue;
      included.set(child.id, { entry: child, isRoot: false });
      queue.push(child);
    }
  }

  fs.mkdirSync(outDir, { recursive: true });
  const ws = readWorkspaceJson(home);
  const pinned = new Set(ws.data.global.pinnedSessionIds || []);
  const images = new Map();
  const files = new Map();
  const manifestSessions = [];
  let totalBytes = 0;
  const ordered = [];
  for (const [id, item] of included.entries()) {
    if (item.isRoot) ordered.push([id, item]);
  }
  for (const [id, item] of included.entries()) {
    if (!item.isRoot) ordered.push([id, item]);
  }
  for (const [id, item] of ordered) {
    const ent = item.entry;
    let text;
    try { text = readLogFileText(ent.file); } catch (e) { fail('无法读取会话 ' + id + ': ' + e.message); }
    const parsed = parseLogText(text, ent.file);
    collectAttachmentRefsFromEvents(parsed.events, images, files, id);
    const base = path.basename(ent.file);
    if (!/^session(?:\.v\d+)?\.jsonl(?:\.zstd)?$/.test(base)) fail('不支持会话日志文件名: ' + base);
    const relLog = path.join('sessions', encodeSegment(id), base).replace(/\\/g, '/');
    const dest = path.join(outDir, 'sessions', encodeSegment(id), base);
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.copyFileSync(ent.file, dest);
    totalBytes += ent.sizeBytes;
    manifestSessions.push({
      id,
      title: extractTitle(parsed.events),
      sourceCwd: ent.header.cwd || '',
      origin: ent.header.origin || null,
      parentSession: ent.header.parentSession || null,
      isRoot: item.isRoot,
      logFile: relLog,
      sizeBytes: ent.sizeBytes,
      pinned: pinned.has(id),
      createdAt: ent.header.createdAt || 0,
      updatedAt: lastEventTime(parsed.events, ent.header.createdAt || ent.mtimeMs),
    });
  }

  const attachments = [];
  const missing = [];
  const copyAttachment = (kind, item) => {
    const ref = item.ref;
    let hex;
    try { hex = hexOfAttachmentId(ref.attachmentId); } catch (e) { missing.push({ type: kind, attachmentId: String(ref.attachmentId), name: ref.name || null, error: e.message }); return; }
    let src;
    let rel;
    if (kind === 'image') {
      src = objectPath(home, 'objects', hex);
      rel = path.join('attachments', 'v1', 'objects', hex.slice(0, 2), hex).replace(/\\/g, '/');
    } else {
      const name = String(ref.name || '');
      if (!name || name !== path.basename(name) || name === '.' || name === '..') {
        missing.push({ type: kind, attachmentId: String(ref.attachmentId), name: name || null, error: 'invalid attachment file name' });
        return;
      }
      const canonical = objectPath(home, 'file-objects', hex);
      const alias = fileAliasPath(home, hex, name);
      src = fs.existsSync(alias) ? alias : (fs.existsSync(canonical) ? canonical : null);
      rel = path.join('attachments', 'v1', 'files', hex.slice(0, 2), hex, name).replace(/\\/g, '/');
    }
    if (!src || !fs.existsSync(src)) {
      missing.push({ type: kind, attachmentId: String(ref.attachmentId), name: ref.name || null, error: 'attachment object not found' });
      return;
    }
    const dest = path.join(outDir, ...rel.split('/'));
    let size;
    try {
      size = copyFileChecked(src, dest, hex, typeof ref.bytes === 'number' ? ref.bytes : undefined);
    } catch (e) {
      fail(`复制附件失败 (${kind} ${ref.attachmentId}): ${e.message}`);
    }
    totalBytes += size;
    attachments.push({
      type: kind,
      attachmentId: String(ref.attachmentId),
      name: kind === 'file' ? String(ref.name) : null,
      mediaType: kind === 'image' ? (ref.mediaType || null) : null,
      size,
      file: rel,
    });
  };
  for (const item of images.values()) copyAttachment('image', item);
  for (const item of files.values()) copyAttachment('file', item);

  const manifest = {
    format: BUNDLE_FORMAT,
    schemaVersion: 1,
    createdAt: nowIso(),
    source: {
      machine: opts.machine || os.hostname(),
      dshHome: home,
      dshVersion: opts['dsh-version'] || '',
    },
    roots,
    sessions: manifestSessions,
    attachments,
    missingAttachments: missing,
  };
  fs.writeFileSync(path.join(outDir, 'manifest.json'), JSON.stringify(manifest, null, 2) + '\n', 'utf8');
  writeResult(opts['result-file'], {
    ok: true,
    outDir,
    roots,
    rootCount: roots.length,
    sessionCount: manifestSessions.length,
    subagentCount: manifestSessions.filter((s) => !s.isRoot).length,
    attachmentCount: attachments.length,
    missingAttachments: missing,
    totalBytes,
    sessions: manifestSessions.map((s) => ({ id: s.id, title: s.title, isRoot: s.isRoot, logFile: s.logFile })),
  });
}

function safeBundlePath(bundleDir, rel) {
  if (typeof rel !== 'string' || rel.length === 0 || path.isAbsolute(rel)) fail('invalid bundle file path: ' + rel);
  const full = path.resolve(bundleDir, rel);
  const relative = path.relative(bundleDir, full);
  if (relative === '' || relative.startsWith('..' + path.sep) || relative === '..' || path.isAbsolute(relative)) {
    fail('bundle path escapes bundle directory: ' + rel);
  }
  return full;
}

function applyHeaderRewrite(header, manifestId, targetCwd, newId, idMap) {
  if (header.type !== 'session' || header.id !== manifestId) fail('session header id mismatch: ' + manifestId);
  header.cwd = targetCwd;
  if (newId) header.id = newId;
  if (idMap && header.parentSession !== undefined) {
    const mapped = idMap.get(String(header.parentSession));
    if (mapped) {
      header.parentSession = mapped;
    } else {
      delete header.parentSession;
      if (header.origin !== undefined) delete header.origin;
    }
  }
}

function rewriteSessionRefsInEvent(event, idMap) {
  if (!event || typeof event !== 'object' || !event.data || typeof event.data !== 'object') return;
  const mapId = (value) => {
    if (typeof value !== 'string') return value;
    const mapped = idMap.get(value);
    return mapped === undefined ? value : mapped;
  };
  const d = event.data;
  switch (event.type) {
    case 'session-log-deepseek/delivery-accepted':
      if (typeof d.sessionId === 'string') d.sessionId = mapId(d.sessionId);
      break;
    case 'job/registered':
    case 'job/settled':
      if (typeof d.owner === 'string') d.owner = mapId(d.owner);
      break;
    case 'team/member':
      if (typeof d.teamId === 'string') d.teamId = mapId(d.teamId);
      if (d.member && typeof d.member === 'object' && typeof d.member.id === 'string') d.member.id = mapId(d.member.id);
      break;
    case 'team/message/queued':
      if (typeof d.teamId === 'string') d.teamId = mapId(d.teamId);
      if (d.message && typeof d.message === 'object') {
        if (typeof d.message.senderId === 'string') d.message.senderId = mapId(d.message.senderId);
        if (typeof d.message.targetId === 'string') d.message.targetId = mapId(d.message.targetId);
      }
      break;
    case 'team/message/delivered':
      if (typeof d.teamId === 'string') d.teamId = mapId(d.teamId);
      if (typeof d.targetId === 'string') d.targetId = mapId(d.targetId);
      break;
    case 'agent/inbox/spliced':
      if (Array.isArray(d.inserted)) {
        for (const message of d.inserted) {
          const source = message && typeof message === 'object' ? message.source : null;
          if (source && typeof source === 'object' && typeof source.teamId === 'string') {
            source.teamId = mapId(source.teamId);
          }
        }
      }
      break;
    case 'user/message':
      if (d.source && typeof d.source === 'object' && typeof d.source.teamId === 'string') {
        d.source.teamId = mapId(d.source.teamId);
      }
      break;
    default:
      break;
  }
}

function rewriteEventLines(text, idMap) {
  if (text.length === 0) return text;
  const trailingNewline = text.endsWith('\n');
  const lines = text.split('\n');
  if (trailingNewline) lines.pop();
  const out = new Array(lines.length);
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (line.length === 0) { out[i] = line; continue; }
    let event;
    try { event = JSON.parse(line); } catch { fail('session event line is not valid JSON at index ' + i); }
    if (event && typeof event === 'object') rewriteSessionRefsInEvent(event, idMap);
    out[i] = JSON.stringify(event);
  }
  return out.join('\n') + (trailingNewline ? '\n' : '');
}

function rewriteHeaderInLog(buf, targetCwd, manifestId, newId, idMap) {
  if (isZstdBuffer(buf)) {
    const frames = scanZstdFrames(buf);
    if (frames.length === 0) fail('empty compressed session log');
    const plain = zlib.zstdDecompressSync(buf.subarray(frames[0].start, frames[0].end)).toString('utf8');
    if (plain.length === 0 || plain.indexOf('\n') !== plain.length - 1) fail('first frame is not exactly one header line');
    let header;
    try { header = JSON.parse(plain.slice(0, -1)); } catch { fail('session header is not JSON'); }
    applyHeaderRewrite(header, manifestId, targetCwd, newId || null, idMap || null);
    const newHeader = JSON.stringify(header) + '\n';
    const newFrame = compressHeaderFrame(newHeader);
    if (idMap) {
      let eventsText = '';
      for (let i = 1; i < frames.length; i++) {
        eventsText += zlib.zstdDecompressSync(buf.subarray(frames[i].start, frames[i].end)).toString('utf8');
      }
      if (eventsText.length === 0) return newFrame;
      const rewrittenEvents = rewriteEventLines(eventsText, idMap);
      return Buffer.concat([newFrame, compressHeaderFrame(rewrittenEvents)]);
    }
    return Buffer.concat([newFrame, buf.subarray(frames[0].end)]);
  }
  const nl = buf.indexOf(0x0a);
  if (nl < 0) fail('session log has no newline');
  let header;
  try { header = JSON.parse(buf.subarray(0, nl).toString('utf8')); } catch { fail('session header is not JSON'); }
  applyHeaderRewrite(header, manifestId, targetCwd, newId || null, idMap || null);
  let rest = buf.subarray(nl + 1).toString('utf8');
  if (idMap) rest = rewriteEventLines(rest, idMap);
  return Buffer.from(JSON.stringify(header) + '\n' + rest, 'utf8');
}

function copyDirToBackup(src, dest) {
  fs.mkdirSync(path.dirname(dest), { recursive: true });
  fs.cpSync(src, dest, { recursive: true, force: true, errorOnExist: false });
}

function writeFileAtomic(file, data) {
  const dir = path.dirname(file);
  fs.mkdirSync(dir, { recursive: true });
  const tmp = path.join(dir, `.${path.basename(file)}.tmp-${process.pid}-${Date.now()}-${Math.random().toString(16).slice(2)}`);
  fs.writeFileSync(tmp, data);
  try { fs.renameSync(tmp, file); }
  catch (e) {
    try { fs.rmSync(tmp, { force: true }); } catch {}
    throw e;
  }
}

function readBundleManifest(bundleDir) {
  const manifestFile = path.join(bundleDir, 'manifest.json');
  if (!fs.existsSync(manifestFile)) fail('manifest.json not found in bundle');
  let manifest;
  try { manifest = JSON.parse(fs.readFileSync(manifestFile, 'utf8')); } catch (e) { fail('manifest.json is invalid: ' + e.message); }
  if (!manifest || manifest.format !== BUNDLE_FORMAT || manifest.schemaVersion !== 1) fail('不支持的会话包格式');
  if (!Array.isArray(manifest.sessions) || manifest.sessions.length === 0) fail('会话包中没有会话');
  if (!Array.isArray(manifest.roots) || manifest.roots.length === 0) fail('会话包没有 roots');
  if (!Array.isArray(manifest.attachments)) manifest.attachments = [];
  if (!Array.isArray(manifest.missingAttachments)) manifest.missingAttachments = [];
  return manifest;
}

function readIdListFile(file) {
  if (!fs.existsSync(file)) fail('ids file does not exist: ' + file);
  const raw = fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, '').trim();
  if (!raw) return [];
  if (raw.startsWith('[')) {
    let parsed;
    try { parsed = JSON.parse(raw); } catch (e) { fail('ids file is not valid JSON: ' + e.message); }
    if (!Array.isArray(parsed)) fail('ids file must contain a JSON array or one id per line');
    return parsed.map(String).filter(Boolean);
  }
  return raw.split(/\r?\n|\s*,\s*/).map((s) => s.trim()).filter(Boolean);
}

function collectDescendantIds(manifest, rootIds) {
  const children = new Map();
  for (const s of manifest.sessions) {
    if (s.parentSession) {
      const parent = String(s.parentSession);
      if (!children.has(parent)) children.set(parent, []);
      children.get(parent).push(String(s.id));
    }
  }
  const included = new Set(rootIds.map(String));
  const queue = Array.from(included);
  while (queue.length > 0) {
    const cur = queue.shift();
    for (const child of (children.get(cur) || [])) {
      if (!included.has(child)) { included.add(child); queue.push(child); }
    }
  }
  return included;
}

function commandListBundle(opts) {
  const bundleDir = path.resolve(opts['bundle-dir'] || '');
  if (!opts['bundle-dir'] || !fs.existsSync(bundleDir)) fail('--bundle-dir is missing or does not exist');
  const manifest = readBundleManifest(bundleDir);
  const byId = new Map(manifest.sessions.map((s) => [String(s.id), s]));
  const roots = [];
  for (const rootRaw of manifest.roots) {
    const rootId = String(rootRaw);
    const s = byId.get(rootId);
    if (!s) fail('manifest root missing from sessions: ' + rootId);
    const included = collectDescendantIds(manifest, [rootId]);
    roots.push({
      id: rootId,
      title: s.title || '',
      sourceCwd: s.sourceCwd || '',
      origin: s.origin || null,
      pinned: !!s.pinned,
      archived: !!s.archived,
      createdAt: s.createdAt || 0,
      updatedAt: s.updatedAt || 0,
      isRoot: true,
      sessionCount: included.size,
      subagentCount: included.size - 1,
    });
  }
  writeResult(opts['result-file'], {
    ok: true,
    bundleDir,
    createdAt: manifest.createdAt || '',
    source: manifest.source || {},
    roots,
    sessionCount: manifest.sessions.length,
    attachmentCount: manifest.attachments.length,
    missingAttachments: manifest.missingAttachments,
    rootCount: roots.length,
  });
}

function collectDeleteIds(idx, rootIds) {
  const children = new Map();
  for (const entry of idx.map.values()) {
    if (entry.header.origin !== 'subagent' || !entry.header.parentSession) continue;
    const parent = String(entry.header.parentSession);
    if (!children.has(parent)) children.set(parent, []);
    children.get(parent).push(String(entry.id));
  }
  const included = new Set(rootIds.map(String));
  const queue = Array.from(included);
  while (queue.length > 0) {
    const cur = queue.shift();
    for (const child of (children.get(cur) || [])) {
      if (!included.has(child)) {
        included.add(child);
        queue.push(child);
      }
    }
  }
  return included;
}

function listSessionDirsForIds(sessionsRoot, ids, idx) {
  const wanted = new Set(ids.map((id) => encodeSegment(String(id))));
  const dirs = new Set();
  for (const id of ids) {
    const entry = idx.map.get(String(id));
    if (entry) dirs.add(path.dirname(entry.file));
  }
  if (fs.existsSync(sessionsRoot)) {
    for (const bucket of fs.readdirSync(sessionsRoot, { withFileTypes: true })) {
      if (!bucket.isDirectory()) continue;
      const bucketPath = path.join(sessionsRoot, bucket.name);
      let subs = [];
      try { subs = fs.readdirSync(bucketPath, { withFileTypes: true }); } catch { continue; }
      for (const sub of subs) {
        if (sub.isDirectory() && wanted.has(sub.name)) dirs.add(path.join(bucketPath, sub.name));
      }
    }
  }
  return Array.from(dirs);
}

function commandDelete(opts) {
  const home = path.resolve(opts['dsh-home'] || '');
  if (!opts['dsh-home'] || !fs.existsSync(home)) fail('DSH_HOME does not exist: ' + home);
  if (!opts['ids-file']) fail('--ids-file is missing');
  const idsFile = path.resolve(String(opts['ids-file']));
  if (!fs.existsSync(idsFile)) fail('ids file does not exist: ' + idsFile);
  const requested = Array.from(new Set(readIdListFile(idsFile)));
  if (requested.length === 0) fail('没有选择要删除的对话');
  const idx = indexSessions(home);
  for (const id of requested) {
    if (!idx.map.has(id)) fail('会话不存在: ' + id);
  }
  const included = collectDeleteIds(idx, requested);
  const deleteIds = Array.from(included);
  const subagentCount = deleteIds.filter((id) => {
    const entry = idx.map.get(id);
    return entry && entry.header.origin === 'subagent';
  }).length;
  const sessionsRoot = path.join(home, 'sessions');
  const dirs = listSessionDirsForIds(sessionsRoot, deleteIds, idx);
  if (dirs.length === 0) fail('找不到要删除的会话目录');
  const ws = readWorkspaceJson(home);
  const data = ws.data;
  const global = data.global;

  let backupDir = '';
  const backupBase = opts['no-backup'] ? null : (opts['backup-dir'] ? path.resolve(String(opts['backup-dir'])) : path.join(os.tmpdir(), 'dsh-session-delete-backups'));
  if (backupBase) {
    fs.mkdirSync(backupBase, { recursive: true });
    const stampName = localStamp();
    backupDir = path.join(backupBase, stampName);
    let suffix = 1;
    while (fs.existsSync(backupDir)) backupDir = path.join(backupBase, `${stampName}-${suffix++}`);
    fs.mkdirSync(backupDir, { recursive: true });
    if (ws.existed) fs.copyFileSync(ws.file, path.join(backupDir, 'workspace.json'));
    for (const dir of dirs) {
      const rel = path.relative(sessionsRoot, dir);
      copyDirToBackup(dir, path.join(backupDir, 'sessions', rel));
    }
    fs.writeFileSync(path.join(backupDir, 'delete-manifest.json'), JSON.stringify({
      format: 'dsh-session-delete-backup',
      schemaVersion: 1,
      createdAt: nowIso(),
      dshHome: home,
      deletedRootIds: requested,
      deletedSessionIds: deleteIds,
      sessions: dirs.map((dir) => ({ relDir: path.relative(home, dir), sessionDir: dir })),
      workspaceFile: ws.existed ? 'workspace.json' : null,
    }, null, 2) + '\n', 'utf8');
  }

  let workspaceRefsRemoved = 0;
  let workspacesTouched = 0;
  const touched = [];
  for (const [wid, rec] of Object.entries(data.tables.workspaces)) {
    if (!rec || !Array.isArray(rec.sessionIds)) continue;
    const before = rec.sessionIds.length;
    rec.sessionIds = rec.sessionIds.filter((id) => !included.has(String(id)));
    const removed = before - rec.sessionIds.length;
    if (removed > 0) {
      workspaceRefsRemoved += removed;
      workspacesTouched++;
      touched.push({ workspaceId: wid, title: rec.title || '', removed });
      rec.updatedAt = nowIso();
    }
  }
  const archivedBefore = global.archivedSessionIds.length;
  global.archivedSessionIds = global.archivedSessionIds.filter((id) => !included.has(String(id)));
  const archivedRemoved = archivedBefore - global.archivedSessionIds.length;
  const pinnedBefore = global.pinnedSessionIds.length;
  global.pinnedSessionIds = global.pinnedSessionIds.filter((id) => !included.has(String(id)));
  const pinnedRemoved = pinnedBefore - global.pinnedSessionIds.length;
  const registryChanged = workspaceRefsRemoved > 0 || archivedRemoved > 0 || pinnedRemoved > 0;

  try {
    for (const dir of dirs) fs.rmSync(dir, { recursive: true, force: true });
    if (registryChanged) writeFileAtomic(ws.file, JSON.stringify(data, null, 2) + '\n');
  } catch (e) {
    if (backupDir) {
      try {
        for (const dir of dirs) {
          const rel = path.relative(sessionsRoot, dir);
          const b = path.join(backupDir, 'sessions', rel);
          try { fs.rmSync(dir, { recursive: true, force: true }); } catch {}
          try { if (fs.existsSync(b)) copyDirToBackup(b, dir); } catch {}
        }
        if (ws.existed) fs.copyFileSync(path.join(backupDir, 'workspace.json'), ws.file);
      } catch {}
    }
    fail('删除失败并已尝试从备份恢复: ' + e.message);
  }
  for (const bucket of new Set(dirs.map((dir) => path.dirname(dir)))) {
    try { if (fs.readdirSync(bucket).length === 0) fs.rmdirSync(bucket); } catch {}
  }

  writeResult(opts['result-file'], {
    ok: true,
    dshHome: home,
    deletedRootIds: requested,
    deletedIds: deleteIds,
    rootCount: deleteIds.length - subagentCount,
    subagentCount,
    removedSessionDirs: dirs.length,
    workspaceRefsRemoved,
    workspacesTouched,
    workspaces: touched,
    archivedRemoved,
    pinnedRemoved,
    registryChanged,
    backupDir,
    backupNote: backupDir ? '备份保存在: ' + backupDir : '未保留备份',
  });
}

function commandImport(opts) {
  const home = path.resolve(opts['dsh-home'] || '');
  if (!opts['dsh-home'] || !fs.existsSync(home)) fail('DSH_HOME does not exist: ' + home);
  const bundleDir = path.resolve(opts['bundle-dir'] || '');
  if (!opts['bundle-dir'] || !fs.existsSync(bundleDir)) fail('--bundle-dir is missing or does not exist');
  const manifestFile = path.join(bundleDir, 'manifest.json');
  if (!fs.existsSync(manifestFile)) fail('manifest.json not found in bundle');
  const manifest = readBundleManifest(bundleDir);
  if (opts['root-ids-file']) {
    const idsFile = path.resolve(String(opts['root-ids-file']));
    const wanted = Array.from(new Set(readIdListFile(idsFile)));
    if (wanted.length === 0) fail('没有选择要导入的会话');
    const allRoots = new Set(manifest.roots.map(String));
    for (const id of wanted) if (!allRoots.has(id)) fail('会话包中没有这个根对话: ' + id);
    const included = collectDescendantIds(manifest, wanted);
    manifest.sessions = manifest.sessions.filter((s) => included.has(String(s.id)));
    manifest.roots = wanted;
  }
  if (!opts['target-workspace']) fail('--target-workspace is required');
  const targetInput = path.resolve(opts['target-workspace']);
  let targetCanonical;
  try {
    if (!fs.statSync(targetInput).isDirectory()) fail('目标工作区不是目录');
    targetCanonical = fs.realpathSync.native(targetInput);
  } catch (e) { fail('目标工作区不存在或无法访问: ' + targetInput + (e && e.message ? ' (' + e.message + ')' : '')); }
  if (!path.isAbsolute(targetCanonical)) fail('目标工作区必须是绝对路径');

  const ws = readWorkspaceJson(home);
  const targetTitle = (opts['workspace-title'] || '').trim();
  const copyMode = !!opts.copy;
  const overwrite = copyMode ? false : !!opts.overwrite;

  const sessionsRoot = path.join(home, 'sessions');
  const existingDirs = new Map();
  if (fs.existsSync(sessionsRoot)) {
    for (const bucket of fs.readdirSync(sessionsRoot, { withFileTypes: true })) {
      if (!bucket.isDirectory()) continue;
      const bucketPath = path.join(sessionsRoot, bucket.name);
      for (const sub of fs.readdirSync(bucketPath, { withFileTypes: true })) {
        if (!sub.isDirectory()) continue;
        if (!existingDirs.has(sub.name)) existingDirs.set(sub.name, []);
        existingDirs.get(sub.name).push(path.join(bucketPath, sub.name));
      }
    }
  }

  const manifestIds = manifest.sessions.map((s) => String(s.id));
  const uniqueIds = new Set(manifestIds);
  if (uniqueIds.size !== manifestIds.length) fail('manifest contains duplicate session ids');
  for (const id of manifest.roots) if (!uniqueIds.has(String(id))) fail('manifest root missing from sessions: ' + id);
  const rootOldIds = manifest.roots.map(String);
  const rootOldSet = new Set(rootOldIds);
  let idMap = null;
  if (copyMode) {
    idMap = new Map();
    const taken = new Set();
    for (const rec of Object.values(ws.data.tables.workspaces)) {
      if (rec && Array.isArray(rec.sessionIds)) for (const sid of rec.sessionIds) taken.add(String(sid));
    }
    const makeNewId = (oldId) => {
      for (;;) {
        const uuid = crypto.randomUUID();
        const candidate = oldId.startsWith('session-') ? 'session-' + uuid : uuid;
        if (taken.has(candidate)) continue;
        if (existingDirs.has(encodeSegment(candidate))) continue;
        taken.add(candidate);
        return candidate;
      }
    };
    for (const s of manifest.sessions) {
      const oldId = String(s.id);
      idMap.set(oldId, makeNewId(oldId));
    }
  }
  const targetBucket = projectKey(targetCanonical);
  const targetSessionDirs = new Map();
  const collisions = [];
  const preparedLogs = [];
  for (const s of manifest.sessions) {
    const oldId = String(s.id);
    const id = copyMode ? idMap.get(oldId) : oldId;
    const enc = encodeSegment(id);
    const oldDirs = existingDirs.get(enc) || [];
    if (oldDirs.length > 0) {
      if (copyMode) fail('为目标会话生成的新 ID 与已有会话冲突: ' + id);
      if (!overwrite) collisions.push(id);
    }
    const relLog = s.logFile;
    const srcLog = safeBundlePath(bundleDir, relLog);
    if (!fs.existsSync(srcLog)) fail('bundle session log missing: ' + relLog);
    const base = path.basename(srcLog);
    if (!/^session(?:\.v\d+)?\.jsonl(?:\.zstd)?$/.test(base)) fail('invalid session log filename in bundle: ' + base);
    const buf = fs.readFileSync(srcLog);
    const rewritten = rewriteHeaderInLog(buf, targetCanonical, oldId, copyMode ? id : null, copyMode ? idMap : null);
    const destDir = path.join(sessionsRoot, targetBucket, enc);
    const destFile = path.join(destDir, base);
    preparedLogs.push({ id, title: s.title || '', destDir, destFile, data: rewritten, isRoot: rootOldSet.has(oldId), sizeBytes: buf.length });
  }
  if (collisions.length > 0) fail('目标 DSH_HOME 中已存在以下会话 ID（未指定覆盖）: ' + collisions.join(', '));

  const attachmentsRoot = path.join(home, 'attachments', 'v1');
  const attachmentWrites = [];
  let attachmentsSkipped = 0;
  for (const a of manifest.attachments) {
    const hex = hexOfAttachmentId(a.attachmentId);
    const rel = a.file;
    const src = safeBundlePath(bundleDir, rel);
    if (!fs.existsSync(src)) fail('bundle attachment missing: ' + rel);
    const data = fs.readFileSync(src);
    if (sha256Hex(data) !== hex) fail('附件包内哈希不匹配: ' + rel);
    if (typeof a.size === 'number' && a.size !== data.length) fail('附件包内大小不匹配: ' + rel);
    const writes = [];
    if (a.type === 'image') {
      writes.push(path.join(attachmentsRoot, 'objects', hex.slice(0, 2), hex));
    } else if (a.type === 'file') {
      const name = String(a.name || '');
      if (!name || name !== path.basename(name) || name === '.' || name === '..') fail('无效附件文件名: ' + rel);
      writes.push(path.join(attachmentsRoot, 'files', hex.slice(0, 2), hex, name));
      writes.push(path.join(attachmentsRoot, 'file-objects', hex.slice(0, 2), hex));
    } else fail('unknown attachment type: ' + a.type);
    for (const dest of writes) {
      if (fs.existsSync(dest)) {
        const existing = sha256Hex(fs.readFileSync(dest));
        if (existing !== hex) fail('目标附件已存在但内容不同: ' + dest);
      } else {
        attachmentWrites.push({ dest, data });
      }
    }
    if (writes.every((w) => fs.existsSync(w))) attachmentsSkipped++;
  }

  // Plan workspace registry changes.
  const data = ws.data;
  const workspaces = data.tables.workspaces;
  const global = data.global;
  let targetId = null;
  for (const [id, rec] of Object.entries(workspaces)) {
    if (rec && typeof rec.path === 'string' && samePath(rec.path, targetCanonical)) { targetId = id; break; }
  }
  const stamp = nowIso();
  let createdWorkspace = false;
  if (targetId === null) {
    targetId = crypto.randomUUID();
    workspaces[targetId] = {
      path: targetCanonical,
      title: targetTitle || path.basename(targetCanonical),
      sessionIds: [],
      createdAt: stamp,
      updatedAt: stamp,
    };
    global.workspaceIds.push(targetId);
    createdWorkspace = true;
  } else {
    const rec = workspaces[targetId];
    rec.path = targetCanonical;
    if (targetTitle) rec.title = targetTitle;
    if (!Array.isArray(rec.sessionIds)) rec.sessionIds = [];
  }
  const targetRec = workspaces[targetId];
  const includedSet = new Set(copyMode ? [] : manifestIds);
  for (const rec of Object.values(workspaces)) {
    if (!Array.isArray(rec.sessionIds)) rec.sessionIds = [];
    const before = rec.sessionIds.length;
    rec.sessionIds = rec.sessionIds.filter((id) => !includedSet.has(String(id)));
    if (rec.sessionIds.length !== before) rec.updatedAt = stamp;
  }
  const rootIds = rootOldIds.map((id) => (copyMode ? idMap.get(id) : id));
  targetRec.sessionIds = rootIds.concat(targetRec.sessionIds.filter((id) => !rootIds.includes(String(id))));
  targetRec.updatedAt = stamp;
  global.initialized = true;
  if (!Array.isArray(global.workspaceIds)) global.workspaceIds = [];
  if (!global.workspaceIds.includes(targetId)) global.workspaceIds.push(targetId);
  if (!global.defaultWorkspaceId || !workspaces[global.defaultWorkspaceId]) global.defaultWorkspaceId = targetId;
  global.archivedSessionIds = (global.archivedSessionIds || []).filter((id) => !includedSet.has(String(id)));
  global.pinnedSessionIds = (global.pinnedSessionIds || []).filter((id) => !includedSet.has(String(id)));
  const pinnedRoots = manifest.sessions.filter((s) => s.isRoot && s.pinned).map((s) => (copyMode ? idMap.get(String(s.id)) : String(s.id)));
  global.pinnedSessionIds = pinnedRoots.concat(global.pinnedSessionIds.filter((id) => !pinnedRoots.includes(String(id))));

  // Backup + apply with rollback.
  const stampName = localStamp();
  const backupBase = opts['no-backup'] ? null : (opts['backup-dir'] ? path.resolve(opts['backup-dir']) : path.join(os.tmpdir(), 'dsh-session-import-backups'));
  let backupDir = '';
  if (backupBase) {
    fs.mkdirSync(backupBase, { recursive: true });
    backupDir = path.join(backupBase, stampName);
    let suffix = 1;
    while (fs.existsSync(backupDir)) backupDir = path.join(backupBase, `${stampName}-${suffix++}`);
    fs.mkdirSync(backupDir, { recursive: true });
    if (ws.existed) fs.copyFileSync(ws.file, path.join(backupDir, 'workspace.json'));
  }

  const overwriteDirs = [];
  if (!copyMode) {
    for (const id of manifestIds) {
      const enc = encodeSegment(id);
      for (const d of (existingDirs.get(enc) || [])) overwriteDirs.push(d);
    }
  }
  const overwrittenBackups = [];
  if (backupDir) {
    for (const srcDir of overwriteDirs) {
      const rel = path.relative(sessionsRoot, srcDir);
      const dest = path.join(backupDir, 'sessions', rel);
      copyDirToBackup(srcDir, dest);
      overwrittenBackups.push({ orig: srcDir, backup: dest });
    }
  }

  const createdSessionDirs = [];
  const createdAttachmentFiles = [];
  const workspaceFile = ws.file;
  try {
    for (const srcDir of overwriteDirs) fs.rmSync(srcDir, { recursive: true, force: true });
    for (const item of preparedLogs) {
      const dirExisted = fs.existsSync(item.destDir);
      fs.mkdirSync(item.destDir, { recursive: true });
      if (!dirExisted) createdSessionDirs.push(item.destDir);
      writeFileAtomic(item.destFile, item.data);
    }
    for (const w of attachmentWrites) {
      const existed = fs.existsSync(w.dest);
      writeFileAtomic(w.dest, w.data);
      if (!existed) createdAttachmentFiles.push(w.dest);
    }
    const wsText = JSON.stringify(data, null, 2) + '\n';
    writeFileAtomic(workspaceFile, wsText);
  } catch (e) {
    // Roll back best-effort.
    if (backupDir) {
      try {
        if (ws.existed) fs.copyFileSync(path.join(backupDir, 'workspace.json'), workspaceFile);
        else fs.rmSync(workspaceFile, { force: true });
      } catch {}
      for (const item of overwrittenBackups) {
        try {
          fs.rmSync(item.orig, { recursive: true, force: true });
          copyDirToBackup(item.backup, item.orig);
        } catch {}
      }
    }
    for (const d of createdSessionDirs) { try { fs.rmSync(d, { recursive: true, force: true }); } catch {} }
    for (const f of createdAttachmentFiles) { try { fs.rmSync(f, { force: true }); } catch {} }
    fail('导入失败并已尝试回滚: ' + e.message);
  }

  writeResult(opts['result-file'], {
    ok: true,
    dshHome: home,
    mode: copyMode ? 'copy' : 'move',
    originalRoots: rootOldIds,
    targetWorkspace: { id: targetId, title: targetRec.title || '', path: targetRec.path, created: createdWorkspace },
    roots: rootIds,
    sessions: preparedLogs.map((p) => ({ id: p.id, title: p.title, isRoot: p.isRoot, logPath: p.destFile })),
    sessionCount: preparedLogs.length,
    subagentCount: preparedLogs.filter((p) => !p.isRoot).length,
    attachmentsCopied: attachmentWrites.length,
    attachmentsSkipped,
    backupDir,
    backupNote: backupDir ? '备份保存在: ' + backupDir : '未保留备份',
  });
}

// ---------------------------------------------------------------------------
// Shared helpers for backup listing / restore / remap / attachment cleanup
// ---------------------------------------------------------------------------

const SESSION_LOG_RE = /^session(?:\.v\d+)?\.jsonl(?:\.zstd)?$/;
const HELPER_EXCLUDED_HOME_DIRS = new Set(['attachments', 'cache', 'logs', 'telemetry', 'dsh-runtimes', 'node_modules']);

function progressFilePath() {
  const f = process.env.DSH_TOOL_PROGRESS_FILE;
  return f && String(f).trim() ? String(f) : '';
}

// Append one "percent<TAB>message\n" line to DSH_TOOL_PROGRESS_FILE. Never throws.
function emitProgress(percent, message) {
  const file = progressFilePath();
  if (!file) return;
  let p = Number(percent);
  if (!Number.isFinite(p)) p = 0;
  p = Math.max(0, Math.min(100, Math.round(p)));
  const msg = String(message == null ? '' : message).replace(/[\r\n\t]+/g, ' ').trim();
  try {
    fs.mkdirSync(path.dirname(path.resolve(file)), { recursive: true });
    fs.appendFileSync(file, `${p}\t${msg}\n`, 'utf8');
  } catch { /* progress reporting must never break the operation */ }
}

function checkCancelled() {
  const file = process.env.DSH_TOOL_CANCEL_FILE;
  if (!file || !String(file).trim()) return;
  let exists = false;
  try { exists = fs.existsSync(String(file)); } catch { exists = false; }
  if (exists) {
    const err = new Error('操作已取消');
    err.code = 'DSH_TOOL_CANCELLED';
    throw err;
  }
}

function pathIsDirectory(p) {
  try { return fs.statSync(p).isDirectory(); } catch { return false; }
}

function pathIsFile(p) {
  try { return fs.statSync(p).isFile(); } catch { return false; }
}

// True when child resolves to parent or below it. Both paths should be resolved first.
function isPathInside(parent, child) {
  const rel = path.relative(parent, child);
  return rel === '' || (rel !== '..' && !rel.startsWith('..' + path.sep) && !path.isAbsolute(rel));
}

function stripTrailingSlashes(p) {
  let s = String(p);
  const root = path.win32.parse(s).root;
  while (s.length > root.length && (s.endsWith('\\') || s.endsWith('/'))) s = s.slice(0, -1);
  return s;
}

// GetFullPath + trailing-backslash removal + case folding, for Windows path comparisons.
function winPathKey(p) {
  if (typeof p !== 'string' || p.length === 0) return '';
  let full;
  try { full = path.win32.resolve(p); } catch { return ''; }
  return stripTrailingSlashes(full).toLowerCase();
}

function normalizeWinTarget(p) {
  return stripTrailingSlashes(path.win32.resolve(p));
}

function safeReadJson(file) {
  try {
    const raw = fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, '');
    return JSON.parse(raw);
  } catch { return null; }
}

function parseTimeMs(value) {
  if (typeof value === 'number' && Number.isFinite(value)) return value < 1e11 ? value * 1000 : value;
  if (typeof value === 'string' && value.trim()) {
    const s = value.trim();
    let ms = Date.parse(s);
    if (!Number.isFinite(ms)) {
      const m = /^(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})$/.exec(s);
      if (m) ms = new Date(Number(m[1]), Number(m[2]) - 1, Number(m[3]), Number(m[4]), Number(m[5]), Number(m[6])).getTime();
    }
    if (Number.isFinite(ms)) return ms;
  }
  return null;
}

// Relative paths (to root) of directories that directly contain a session log file.
function collectSessionDirRels(root) {
  const result = [];
  const visit = (dir, rel) => {
    let entries;
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    let hasLog = false;
    const subdirs = [];
    for (const ent of entries) {
      if (ent.isDirectory()) subdirs.push(ent.name);
      else if (ent.isFile() && SESSION_LOG_RE.test(ent.name)) hasLog = true;
    }
    if (hasLog) {
      if (rel) result.push(rel);
      return;
    }
    for (const name of subdirs) visit(path.join(dir, name), rel ? path.join(rel, name) : name);
  };
  if (pathIsDirectory(root)) visit(root, '');
  return result;
}

// Fallback for unusual backups: leaf directories that contain at least one file.
function collectLeafDirRels(root) {
  const result = [];
  const visit = (dir, rel) => {
    let entries;
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    const subdirs = entries.filter((e) => e.isDirectory());
    const hasFile = entries.some((e) => e.isFile());
    if (subdirs.length === 0) {
      if (hasFile && rel) result.push(rel);
      return;
    }
    for (const sub of subdirs) visit(path.join(dir, sub.name), rel ? path.join(rel, sub.name) : sub.name);
  };
  if (pathIsDirectory(root)) visit(root, '');
  return result;
}

// ---------------------------------------------------------------------------
// list-backups
// ---------------------------------------------------------------------------

function buildBackupEntry(type, dir) {
  const name = path.basename(dir);
  let stat;
  try { stat = fs.statSync(dir); } catch (e) { fail('无法读取备份目录 ' + dir + ': ' + e.message); }
  let createdAtMs = stat.mtimeMs;
  let summary = '';
  let workspaceCount;
  let sessionCount;

  if (type === 'full') {
    const info = safeReadJson(path.join(dir, 'backup-info.json'));
    const wsInfo = info && info.workspaces;
    if (info && typeof info.workspaceCount === 'number' && Number.isFinite(info.workspaceCount)) workspaceCount = info.workspaceCount;
    else if (Array.isArray(wsInfo)) workspaceCount = wsInfo.length;
    else {
      const ws = safeReadJson(path.join(dir, 'dsh-home', 'storages', 'workspace.json'));
      if (ws && ws.tables && ws.tables.workspaces && typeof ws.tables.workspaces === 'object' && !Array.isArray(ws.tables.workspaces)) {
        workspaceCount = Object.keys(ws.tables.workspaces).length;
      } else if (pathIsDirectory(path.join(dir, 'workspaces'))) {
        try {
          workspaceCount = fs.readdirSync(path.join(dir, 'workspaces'), { withFileTypes: true }).filter((e) => e.isDirectory()).length;
        } catch { /* optional */ }
      }
    }
    if (info && typeof info.sessionCount === 'number' && Number.isFinite(info.sessionCount)) sessionCount = info.sessionCount;
    else if (info && Array.isArray(info.sessions)) sessionCount = info.sessions.length;
    else if (pathIsDirectory(path.join(dir, 'dsh-home', 'sessions'))) sessionCount = collectSessionDirRels(path.join(dir, 'dsh-home', 'sessions')).length;
    const t = parseTimeMs(info && (info.createdAt || info.created || info.timestamp || info.time || info.date));
    if (t !== null) createdAtMs = t;
    if (workspaceCount !== undefined) summary = `全量备份（${workspaceCount} 个工作区）`;
    else if (sessionCount !== undefined) summary = `全量备份（${sessionCount} 个对话）`;
    else summary = '全量备份';
  } else if (type === 'import') {
    const info = safeReadJson(path.join(dir, 'backup-info.json')) || safeReadJson(path.join(dir, 'import-manifest.json'));
    if (info && typeof info.workspaceCount === 'number' && Number.isFinite(info.workspaceCount)) workspaceCount = info.workspaceCount;
    else if (info && Array.isArray(info.workspaces)) workspaceCount = info.workspaces.length;
    if (info && typeof info.sessionCount === 'number' && Number.isFinite(info.sessionCount)) sessionCount = info.sessionCount;
    else if (info && Array.isArray(info.sessions)) sessionCount = info.sessions.length;
    else if (pathIsDirectory(path.join(dir, 'sessions'))) sessionCount = collectSessionDirRels(path.join(dir, 'sessions')).length;
    const t = parseTimeMs(info && (info.createdAt || info.created || info.timestamp || info.time || info.date));
    if (t !== null) createdAtMs = t;
    summary = sessionCount !== undefined ? `导入对话前备份（${sessionCount} 个对话）` : '导入对话前备份';
  } else if (type === 'delete') {
    let manifest;
    try { manifest = JSON.parse(fs.readFileSync(path.join(dir, 'delete-manifest.json'), 'utf8').replace(/^\uFEFF/, '')); }
    catch (e) { fail('delete-manifest.json 不是有效 JSON: ' + e.message); }
    if (!manifest || typeof manifest !== 'object' || Array.isArray(manifest)) fail('delete-manifest.json 内容无效');
    if (Array.isArray(manifest.sessions)) sessionCount = manifest.sessions.length;
    else if (typeof manifest.sessionCount === 'number' && Number.isFinite(manifest.sessionCount)) sessionCount = manifest.sessionCount;
    const t = parseTimeMs(manifest.createdAt || manifest.created || manifest.timestamp || manifest.time);
    if (t !== null) createdAtMs = t;
    const marker = String(manifest.format || '') + ' ' + String(manifest.reason || '') + ' ' + String(manifest.kind || '');
    const isSafety = manifest.reason === 'restore-safety' || /safety/i.test(marker);
    const label = isSafety ? '恢复前安全备份' : '删除对话前备份';
    summary = sessionCount !== undefined ? `${label}（${sessionCount} 个对话）` : label;
  } else {
    fail('unknown backup type: ' + type);
  }

  const entry = { type, name, path: dir, createdAt: new Date(createdAtMs).toISOString(), createdAtMs, summary };
  if (workspaceCount !== undefined) entry.workspaceCount = workspaceCount;
  if (sessionCount !== undefined) entry.sessionCount = sessionCount;
  return entry;
}

function commandListBackups(opts) {
  if (!opts['backup-dir']) fail('--backup-dir is required');
  const base = path.resolve(String(opts['backup-dir']));
  if (!pathIsDirectory(base)) fail('backup directory does not exist: ' + base);
  const entries = [];
  const warnings = [];
  const seen = new Set();
  // Known non-full-backup containers that may live directly under the backup base.
  // They are either scanned separately (session-*) or intentionally not listed (attachment-cleanup).
  const CONTAINER_DIRS = new Set(['backups', 'session-imports', 'session-deletes', 'session-restores', 'attachment-cleanup']);
  // Real layout: full backups live directly under <BackupDir>\<stamp>; session backups
  // under <BackupDir>\session-imports|deletes|restores\<stamp>. Older layouts nested
  // everything below <base>\backups\*; keep supporting that too and de-duplicate.
  const roots = [base];
  const legacyRoot = path.join(base, 'backups');
  if (pathIsDirectory(legacyRoot)) roots.push(legacyRoot);
  const addEntry = (type, dir) => {
    const key = path.resolve(dir).toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    entries.push(buildBackupEntry(type, dir));
  };
  const scanType = (root, sub, type, recognize, skipContainers) => {
    const parent = sub ? path.join(root, sub) : root;
    let children;
    try {
      if (!pathIsDirectory(parent)) return;
      children = fs.readdirSync(parent, { withFileTypes: true });
    } catch (e) {
      warnings.push(`无法读取目录 ${parent}: ${e.message}`);
      return;
    }
    for (const ent of children) {
      if (!ent.isDirectory()) continue;
      if (skipContainers && CONTAINER_DIRS.has(ent.name.toLowerCase())) continue;
      const dir = path.join(parent, ent.name);
      try {
        if (!recognize(dir)) continue;
        addEntry(type, dir);
      } catch (e) {
        warnings.push(`跳过无法识别的备份 ${dir}: ${e.message}`);
      }
    }
  };
  const isFull = (dir) =>
    pathIsDirectory(path.join(dir, 'dsh-home')) || pathIsDirectory(path.join(dir, 'workspaces')) || pathIsFile(path.join(dir, 'backup-info.json'));
  const isImport = (dir) =>
    pathIsFile(path.join(dir, 'workspace.json')) || pathIsDirectory(path.join(dir, 'sessions')) || pathIsFile(path.join(dir, 'backup-info.json')) || pathIsFile(path.join(dir, 'import-manifest.json'));
  const isDelete = (dir) => pathIsFile(path.join(dir, 'delete-manifest.json'));
  for (const root of roots) {
    // full backups: direct children of the backup dir (real layout) or of <base>\backups (legacy)
    scanType(root, '', 'full', isFull, true);
    scanType(root, 'session-imports', 'import', isImport, false);
    scanType(root, 'session-deletes', 'delete', isDelete, false);
    // Safety backups written by restore-backup (--safety-backup-dir <base>\session-restores) share
    // the delete-backup layout and are listed as type 'delete' with a distinct summary.
    scanType(root, 'session-restores', 'delete', isDelete, false);
  }
  entries.sort((a, b) => (b.createdAtMs - a.createdAtMs) || String(b.path).localeCompare(String(a.path)));
  writeResult(opts['result-file'], { ok: true, backupDir: base, entries, warnings });
}

// ---------------------------------------------------------------------------
// restore-backup (session import / delete backups only)
// ---------------------------------------------------------------------------

// Validate a manifest relDir and map it to a path below <home>\sessions.
function resolveSessionRelDir(relDir, home) {
  if (typeof relDir !== 'string' || relDir.trim() === '') fail('备份清单中的 relDir 无效');
  if (relDir.indexOf('\u0000') >= 0) fail('relDir 包含非法字符: ' + relDir);
  const raw = relDir.replace(/\//g, '\\');
  if (path.win32.isAbsolute(raw) || raw.startsWith('\\') || /^[A-Za-z]:/.test(raw)) fail('relDir 不能是绝对路径: ' + relDir);
  const rawParts = raw.split('\\');
  if (rawParts.some((p) => p === '..')) fail('relDir 不能包含 "..": ' + relDir);
  const parts = rawParts.filter((p) => p !== '' && p !== '.');
  if (parts.length === 0 || parts.some((p) => p.indexOf(':') >= 0)) fail('relDir 无效: ' + relDir);
  const hasSessionsPrefix = parts[0].toLowerCase() === 'sessions';
  const sessionParts = hasSessionsPrefix ? parts.slice(1) : parts;
  if (sessionParts.length === 0) fail('relDir 无效: ' + relDir);
  const sessionsRoot = path.resolve(home, 'sessions');
  const target = path.resolve(sessionsRoot, sessionParts.join(path.sep));
  if (!isPathInside(sessionsRoot, target) || winPathKey(target) === winPathKey(sessionsRoot)) fail('relDir 越界，必须位于 DSH_HOME\\sessions 下: ' + relDir);
  return {
    raw,
    hasSessionsPrefix,
    relInSessions: sessionParts.join(path.sep),
    relInHome: path.join('sessions', sessionParts.join(path.sep)),
    target,
  };
}

function collectRestoreItems(type, backupDir, home, warnings) {
  const items = [];
  const seen = new Set();
  if (type === 'delete') {
    let manifest;
    try { manifest = JSON.parse(fs.readFileSync(path.join(backupDir, 'delete-manifest.json'), 'utf8').replace(/^\uFEFF/, '')); }
    catch (e) { fail('delete-manifest.json 不是有效 JSON: ' + e.message); }
    if (!manifest || typeof manifest !== 'object' || Array.isArray(manifest)) fail('delete-manifest.json 内容无效');
    if (!Array.isArray(manifest.sessions)) fail('delete-manifest.json 缺少 sessions 列表');
    for (const s of manifest.sessions) {
      const relDir = s && typeof s === 'object' ? s.relDir : s;
      if (typeof relDir !== 'string') fail('delete-manifest.json 中存在无效的 relDir');
      const norm = resolveSessionRelDir(relDir, home);
      const candidates = norm.hasSessionsPrefix
        ? [path.resolve(backupDir, norm.raw), path.resolve(backupDir, 'sessions', norm.relInSessions)]
        : [path.resolve(backupDir, 'sessions', norm.raw), path.resolve(backupDir, norm.raw)];
      let srcDir = null;
      for (const c of candidates) {
        if (isPathInside(backupDir, c) && pathIsDirectory(c)) { srcDir = c; break; }
      }
      if (!srcDir) fail('备份中缺少会话目录: ' + relDir);
      const key = winPathKey(norm.target);
      if (seen.has(key)) continue;
      seen.add(key);
      items.push({ srcDir, destDir: norm.target, relInHome: norm.relInHome, relInSessions: norm.relInSessions });
    }
  } else {
    const sessionsRoot = path.join(backupDir, 'sessions');
    if (pathIsDirectory(sessionsRoot)) {
      let rels = collectSessionDirRels(sessionsRoot);
      if (rels.length === 0) rels = collectLeafDirRels(sessionsRoot);
      if (rels.length === 0) warnings.push('备份的 sessions 目录中没有可恢复的会话目录');
      const homeSessions = path.resolve(home, 'sessions');
      for (const rel of rels) {
        const srcDir = path.join(sessionsRoot, rel);
        const target = path.resolve(homeSessions, rel);
        if (!isPathInside(homeSessions, target) || winPathKey(target) === winPathKey(homeSessions)) fail('备份中会话目录路径越界: ' + rel);
        const key = winPathKey(target);
        if (seen.has(key)) continue;
        seen.add(key);
        items.push({ srcDir, destDir: target, relInHome: path.join('sessions', rel), relInSessions: rel });
      }
    } else {
      warnings.push('备份中没有 sessions 目录，未恢复会话目录');
    }
  }
  return items;
}

function commandRestoreBackup(opts) {
  const backupDir = path.resolve(String(opts['backup-path'] || ''));
  if (!opts['backup-path'] || !pathIsDirectory(backupDir)) fail('--backup-path is missing or does not exist');
  const home = path.resolve(String(opts['dsh-home'] || ''));
  if (!opts['dsh-home'] || !pathIsDirectory(home)) fail('DSH_HOME does not exist: ' + home);
  const warnings = [];

  let type;
  if (pathIsFile(path.join(backupDir, 'delete-manifest.json'))) type = 'delete';
  else if (pathIsFile(path.join(backupDir, 'workspace.json')) || pathIsDirectory(path.join(backupDir, 'sessions'))) type = 'import';
  else fail('无法识别的备份目录（需要 delete-manifest.json、workspace.json 或 sessions）: ' + backupDir);

  emitProgress(0, 'Reading backup...');
  checkCancelled();

  const items = collectRestoreItems(type, backupDir, home, warnings);

  // Read + validate workspace.json from the backup before touching anything.
  const backupWsFile = path.join(backupDir, 'workspace.json');
  let wsBuf = null;
  if (pathIsFile(backupWsFile)) {
    wsBuf = fs.readFileSync(backupWsFile);
    let parsed;
    try { parsed = JSON.parse(wsBuf.toString('utf8').replace(/^\uFEFF/, '')); }
    catch (e) { fail('备份中的 workspace.json 不是有效 JSON: ' + e.message); }
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) fail('备份中的 workspace.json 内容无效');
  } else if (type === 'import') {
    warnings.push('备份中没有 workspace.json，仅恢复会话目录');
  }
  if (items.length === 0 && !wsBuf) fail('备份中没有可恢复的会话或 workspace.json');
  if (items.length === 0 && wsBuf) warnings.push('备份中没有会话目录，仅恢复 workspace.json');
  const wsFile = path.join(home, 'storages', 'workspace.json');

  // Optional safety backup of everything that will be overwritten.
  let safetyBackupDir = '';
  let safetyManifest = '';
  if (opts['safety-backup-dir']) {
    checkCancelled();
    emitProgress(10, 'Creating safety backup...');
    const safetyBase = path.resolve(String(opts['safety-backup-dir']));
    let stageDir = '';
    try {
      fs.mkdirSync(safetyBase, { recursive: true });
      const stampName = localStamp();
      stageDir = path.join(safetyBase, stampName);
      let suffix = 1;
      while (fs.existsSync(stageDir)) stageDir = path.join(safetyBase, `${stampName}-${suffix++}`);
      fs.mkdirSync(stageDir, { recursive: true });
      const backedSessions = [];
      for (const it of items) {
        if (!fs.existsSync(it.destDir)) continue;
        copyDirToBackup(it.destDir, path.join(stageDir, 'sessions', it.relInSessions));
        backedSessions.push({ relDir: path.join('sessions', it.relInSessions), sessionDir: it.destDir });
      }
      let wsBacked = false;
      if (pathIsFile(wsFile)) {
        fs.copyFileSync(wsFile, path.join(stageDir, 'workspace.json'));
        wsBacked = true;
      }
      const safetyManifestObj = {
        format: 'dsh-session-restore-safety-backup',
        schemaVersion: 1,
        type: 'delete',
        createdAt: nowIso(),
        reason: 'restore-safety',
        dshHome: home,
        restoredFrom: backupDir,
        restoreType: type,
        sessions: backedSessions,
        workspaceFile: wsBacked ? 'workspace.json' : null,
      };
      fs.writeFileSync(path.join(stageDir, 'delete-manifest.json'), JSON.stringify(safetyManifestObj, null, 2) + '\n', 'utf8');
      safetyBackupDir = stageDir;
      safetyManifest = path.join(stageDir, 'delete-manifest.json');
    } catch (e) {
      if (stageDir) { try { fs.rmSync(stageDir, { recursive: true, force: true }); } catch {} }
      if (e && e.code === 'DSH_TOOL_CANCELLED') throw e;
      fail('创建安全备份失败，未修改任何内容: ' + (e && e.message ? e.message : String(e)));
    }
  }

  // Stage every restored directory next to its target, then swap atomically.
  const stamp = `${localStamp()}-${process.pid}`;
  let counter = 0;
  const staged = [];
  const swapped = [];
  let wsPrev = null;
  let wsWritten = false;
  try {
    checkCancelled();
    emitProgress(30, 'Preparing restore...');
    for (const it of items) {
      checkCancelled();
      const parent = path.dirname(it.destDir);
      fs.mkdirSync(parent, { recursive: true });
      const tmpNew = path.join(parent, `.restore-new-${stamp}-${counter++}`);
      const tmpOld = path.join(parent, `.restore-old-${stamp}-${counter++}`);
      fs.cpSync(it.srcDir, tmpNew, { recursive: true, force: true, errorOnExist: false });
      staged.push({ ...it, tmpNew, tmpOld, existed: fs.existsSync(it.destDir), swapped: false });
    }
    checkCancelled();
    if (wsBuf) {
      wsPrev = { file: wsFile, existed: fs.existsSync(wsFile), buf: fs.existsSync(wsFile) ? fs.readFileSync(wsFile) : null };
    }
    emitProgress(60, 'Restoring session directories...');
    for (const st of staged) {
      checkCancelled();
      if (st.existed) fs.renameSync(st.destDir, st.tmpOld);
      try { fs.renameSync(st.tmpNew, st.destDir); }
      catch (e) {
        if (st.existed && fs.existsSync(st.tmpOld)) { try { fs.renameSync(st.tmpOld, st.destDir); } catch {} }
        throw e;
      }
      st.swapped = true;
      swapped.push(st);
    }
    checkCancelled();
    emitProgress(85, 'Restoring workspace.json...');
    if (wsBuf) {
      writeFileAtomic(wsFile, wsBuf);
      wsWritten = true;
    }
    for (const st of staged) { try { fs.rmSync(st.tmpOld, { recursive: true, force: true }); } catch {} }
  } catch (e) {
    const anyApplied = swapped.length > 0 || wsWritten;
    if (wsWritten && wsPrev) {
      try {
        if (wsPrev.existed) writeFileAtomic(wsPrev.file, wsPrev.buf);
        else fs.rmSync(wsPrev.file, { force: true });
      } catch {}
    }
    for (const st of swapped.slice().reverse()) {
      try { fs.rmSync(st.destDir, { recursive: true, force: true }); } catch {}
      if (st.existed) { try { fs.renameSync(st.tmpOld, st.destDir); } catch {} }
    }
    for (const st of staged) {
      try { fs.rmSync(st.tmpNew, { recursive: true, force: true }); } catch {}
      if (st.existed && !fs.existsSync(st.destDir) && fs.existsSync(st.tmpOld)) {
        try { fs.renameSync(st.tmpOld, st.destDir); } catch {}
      }
    }
    const msg = e && e.message ? e.message : String(e);
    if (e && e.code === 'DSH_TOOL_CANCELLED') fail(anyApplied ? '操作已取消（恢复已回滚）' : '操作已取消');
    fail('恢复失败并已尝试回滚: ' + msg);
  }

  emitProgress(100, 'Restore complete');
  const restoredSessionDirs = items.map((it) => it.destDir);
  writeResult(opts['result-file'], {
    ok: true,
    type,
    backupPath: backupDir,
    dshHome: home,
    restoredSessionDirs,
    restoredDirs: restoredSessionDirs,
    restoredDirCount: restoredSessionDirs.length,
    restoredWorkspaceJson: !!wsBuf,
    workspaceJsonRestored: !!wsBuf,
    restoredWorkspaceJsonPath: wsBuf ? wsFile : null,
    safetyBackupDir,
    safetyManifest,
    warnings,
  });
}

// ---------------------------------------------------------------------------
// remap
// ---------------------------------------------------------------------------

// Parse the first zstd frame as exactly one session header line. Throws on any damage.
function parseHeaderFrameStrict(buf, file) {
  let frames;
  try { frames = scanZstdFrames(buf); } catch (e) { fail('会话日志不是有效的 zstd 多帧文件: ' + file + ': ' + e.message); }
  if (frames.length === 0) fail('会话日志为空: ' + file);
  let plain;
  try { plain = zlib.zstdDecompressSync(buf.subarray(frames[0].start, frames[0].end)).toString('utf8'); }
  catch (e) { fail('无法解压会话头帧: ' + file + ': ' + e.message); }
  let line;
  let rest;
  const nl = plain.indexOf('\n');
  if (nl < 0) { line = plain.replace(/\r$/, ''); rest = ''; }
  else { line = plain.slice(0, nl).replace(/\r$/, ''); rest = plain.slice(nl + 1); }
  if (rest.trim() !== '') fail('会话日志首帧不是单行头记录: ' + file);
  let header;
  try { header = JSON.parse(line); } catch { fail('会话头不是有效 JSON: ' + file); }
  if (!header || typeof header !== 'object' || Array.isArray(header) || header.type !== 'session') fail('会话头不是 session 记录: ' + file);
  if (typeof header.id !== 'string' || header.id.length === 0) fail('会话头缺少 id: ' + file);
  return { frames, header, headerText: plain };
}

function commandRemap(opts) {
  if (!opts['dsh-home']) fail('--dsh-home is required');
  if (!opts['map-file']) fail('--map-file is required');
  const home = path.resolve(String(opts['dsh-home']));
  if (!pathIsDirectory(home)) fail('DSH_HOME does not exist: ' + home);
  const dryRun = !!opts['dry-run'];
  const warnings = [];
  emitProgress(0, 'Reading path map...');
  checkCancelled();

  const mapFile = path.resolve(String(opts['map-file']));
  let mapRaw;
  try { mapRaw = JSON.parse(fs.readFileSync(mapFile, 'utf8').replace(/^\uFEFF/, '')); }
  catch (e) { fail('无法读取 --map-file: ' + e.message); }
  if (!mapRaw || typeof mapRaw !== 'object' || Array.isArray(mapRaw)) fail('--map-file 必须是扁平的 JSON 对象 {源路径: 目标路径}');
  const map = {};
  const mapKeys = new Map();
  for (const src of Object.keys(mapRaw)) {
    const dst = mapRaw[src];
    if (typeof src !== 'string' || typeof dst !== 'string' || src.trim() === '' || dst.trim() === '') fail('映射的键和值都必须是非空路径字符串: ' + src);
    if (!path.win32.isAbsolute(src) || !path.win32.isAbsolute(dst)) fail('映射的键和值都必须是绝对路径: ' + src + ' -> ' + dst);
    if (src.indexOf('\u0000') >= 0 || dst.indexOf('\u0000') >= 0) fail('映射路径包含非法字符');
    const key = winPathKey(src);
    const target = normalizeWinTarget(dst);
    if (mapKeys.has(key)) {
      if (winPathKey(mapKeys.get(key).target) !== winPathKey(target)) fail('映射中存在冲突的目标路径: ' + src);
      continue;
    }
    mapKeys.set(key, { source: src, target, key });
    map[src] = dst;
  }

  // ---- workspace.json (read + compute updates; written later) ----
  const wsFile = path.join(home, 'storages', 'workspace.json');
  const wsPlan = { file: wsFile, count: 0, raw: null, data: null, changed: false };
  if (!pathIsFile(wsFile)) {
    warnings.push('未找到 storages\\workspace.json，跳过工作区路径更新');
  } else {
    let raw;
    try { raw = fs.readFileSync(wsFile); } catch (e) { fail('无法读取 workspace.json: ' + e.message); }
    let data;
    try { data = JSON.parse(raw.toString('utf8').replace(/^\uFEFF/, '')); } catch (e) { fail('workspace.json 不是有效 JSON: ' + e.message); }
    if (!data || typeof data !== 'object' || Array.isArray(data)) fail('workspace.json 内容无效');
    const wsMap = data.tables && data.tables.workspaces;
    if (wsMap && typeof wsMap === 'object' && !Array.isArray(wsMap)) {
      for (const id of Object.keys(wsMap)) {
        const rec = wsMap[id];
        if (!rec || typeof rec !== 'object' || Array.isArray(rec) || typeof rec.path !== 'string') continue;
        const hit = mapKeys.get(winPathKey(rec.path));
        if (hit && rec.path !== hit.target) { rec.path = hit.target; wsPlan.count++; }
      }
    }
    if (wsPlan.count > 0) { wsPlan.changed = true; wsPlan.raw = raw; wsPlan.data = data; }
  }

  // ---- scan every current-format session log ----
  emitProgress(10, 'Scanning sessions...');
  const sessionsRoot = path.join(home, 'sessions');
  const allFiles = [];
  if (pathIsDirectory(sessionsRoot)) walkFiles(sessionsRoot, allFiles);
  const logFiles = allFiles.filter((f) => path.basename(f) === 'session.v4.jsonl.zstd').sort();
  const plans = [];
  let changedCount = 0;
  for (const file of logFiles) {
    checkCancelled();
    let buf;
    try { buf = fs.readFileSync(file); } catch (e) { fail('无法读取会话日志: ' + file + ': ' + e.message); }
    let parsed;
    try { parsed = parseHeaderFrameStrict(buf, file); }
    catch (e) { fail('校验会话日志失败，未修改任何内容: ' + e.message); }
    const cwd = parsed.header.cwd;
    if (typeof cwd !== 'string' || cwd === '') continue;
    const hit = mapKeys.get(winPathKey(cwd));
    if (!hit) continue;
    const changed = cwd !== hit.target;
    let newBuf = null;
    if (changed) {
      parsed.header.cwd = hit.target;
      const newHeaderText = JSON.stringify(parsed.header) + '\n';
      let newHeaderFrame;
      try { newHeaderFrame = compressHeaderFrame(newHeaderText); } catch (e) { fail('压缩会话头帧失败: ' + file + ': ' + e.message); }
      newBuf = Buffer.concat([newHeaderFrame, buf.subarray(parsed.frames[0].end)]);
      // Verify the rewritten log before any write: same frame count, valid header checksum,
      // and event frames byte-identical to the original.
      let ok = false;
      try {
        const nf = scanZstdFrames(newBuf);
        ok = nf.length === parsed.frames.length
          && nf[0].end === newHeaderFrame.length
          && zlib.zstdDecompressSync(newBuf.subarray(nf[0].start, nf[0].end)).toString('utf8') === newHeaderText
          && Buffer.compare(newBuf.subarray(nf[0].end), buf.subarray(parsed.frames[0].end)) === 0;
      } catch { ok = false; }
      if (!ok) fail('重写会话头帧校验失败，未修改任何内容: ' + file);
      changedCount++;
    }
    const oldDir = path.dirname(file);
    const newDir = path.join(sessionsRoot, projectKey(hit.target), encodeSegment(parsed.header.id));
    if (!isPathInside(sessionsRoot, newDir) || winPathKey(newDir) === winPathKey(sessionsRoot)) fail('会话目标目录越界: ' + newDir);
    const needMove = winPathKey(oldDir) !== winPathKey(newDir);
    plans.push({ file, buf, oldDir, newDir, newBuf, changed, needMove, id: parsed.header.id, oldCwd: cwd, newCwd: hit.target });
  }

  // ---- preflight directory moves (grouped by source directory) ----
  const moveMap = new Map();
  for (const p of plans) {
    if (!p.needMove) continue;
    const oldKey = winPathKey(p.oldDir);
    let g = moveMap.get(oldKey);
    if (!g) { g = { oldDir: p.oldDir, newDir: p.newDir, sessionId: p.id, removeEmptyDest: false, createdParent: null }; moveMap.set(oldKey, g); }
    else if (winPathKey(g.newDir) !== winPathKey(p.newDir)) fail('同一会话目录中的日志映射到不同目标目录，无法安全移动: ' + p.oldDir);
  }
  const moves = Array.from(moveMap.values());
  const destSeen = new Map();
  for (const g of moves) {
    const dk = winPathKey(g.newDir);
    if (destSeen.has(dk)) fail('多个会话目录映射到同一目标目录: ' + g.newDir);
    destSeen.set(dk, g);
    if (winPathKey(g.oldDir) === dk) continue;
    if (fs.existsSync(g.newDir)) {
      let entries;
      try { entries = fs.readdirSync(g.newDir); } catch (e) { fail('无法检查目标目录: ' + g.newDir + ': ' + e.message); }
      if (entries.length > 0) fail('目标会话目录已存在且非空: ' + g.newDir);
      g.removeEmptyDest = true;
    }
  }

  const movedOut = moves.map((g) => ({ sessionId: g.sessionId, from: g.oldDir, to: g.newDir, wouldMove: dryRun }));
  const changedOut = plans.filter((p) => p.changed).map((p) => ({
    sessionId: p.id,
    file: p.needMove ? path.join(p.newDir, path.basename(p.file)) : p.file,
    oldCwd: p.oldCwd,
    newCwd: p.newCwd,
  }));

  if (dryRun) {
    emitProgress(100, 'Dry run complete');
    writeResult(opts['result-file'], {
      ok: true, dryRun: true, dshHome: home,
      workspacesUpdated: wsPlan.count,
      sessionsScanned: logFiles.length,
      sessionsChanged: changedCount,
      sessionsMoved: moves.length,
      map, warnings, changed: changedOut, moved: movedOut,
    });
    return;
  }

  // ---- apply: stage temp logs, write workspace.json, move dirs, swap logs ----
  const stamp = `${process.pid}-${Date.now()}-${Math.random().toString(16).slice(2, 8)}`;
  const tempPlans = plans.filter((p) => p.changed);
  let idx = 0;
  const appliedMoves = [];
  const renamed = [];
  let wsWritten = false;
  const cleanupTemps = () => {
    for (const p of tempPlans) {
      if (!p.tmp) continue;
      const candidates = [p.tmp];
      const rel = path.basename(p.tmp);
      candidates.push(path.join(p.oldDir, rel), path.join(p.newDir, rel));
      for (const f of candidates) { try { fs.rmSync(f, { force: true }); } catch {} }
    }
  };
  try {
    checkCancelled();
    emitProgress(25, 'Staging rewritten session logs...');
    for (const p of tempPlans) {
      p.tmp = path.join(p.oldDir, `.session.remap-${stamp}-${idx++}.tmp`);
      fs.writeFileSync(p.tmp, p.newBuf);
    }
    checkCancelled();
    emitProgress(50, 'Updating workspace.json...');
    if (wsPlan.changed) {
      writeFileAtomic(wsFile, Buffer.from(JSON.stringify(wsPlan.data, null, 2) + '\n', 'utf8'));
      wsWritten = true;
    }
    checkCancelled();
    emitProgress(65, 'Moving session directories...');
    for (const g of moves) {
      checkCancelled();
      if (g.removeEmptyDest) {
        try { fs.rmdirSync(g.newDir); } catch (e) { fail('无法移除空的旧目标目录: ' + g.newDir + ': ' + e.message); }
      }
      const parent = path.dirname(g.newDir);
      if (!fs.existsSync(parent)) { fs.mkdirSync(parent, { recursive: true }); g.createdParent = parent; }
      fs.renameSync(g.oldDir, g.newDir);
      appliedMoves.push(g);
    }
    checkCancelled();
    emitProgress(85, 'Writing remapped session logs...');
    for (const p of tempPlans) {
      checkCancelled();
      const curTmp = p.needMove ? path.join(p.newDir, path.basename(p.tmp)) : p.tmp;
      const finalFile = path.join(p.needMove ? p.newDir : p.oldDir, path.basename(p.file));
      fs.renameSync(curTmp, finalFile);
      renamed.push(p);
    }
    emitProgress(100, 'Remap complete');
  } catch (e) {
    // Roll back: directories first, then original log bytes, then workspace.json, then temps.
    for (const g of appliedMoves.slice().reverse()) {
      try { fs.renameSync(g.newDir, g.oldDir); } catch {}
      if (g.removeEmptyDest) { try { fs.mkdirSync(g.newDir, { recursive: true }); } catch {} }
      if (g.createdParent) { try { fs.rmdirSync(g.createdParent); } catch {} }
    }
    for (const p of renamed.slice().reverse()) {
      try { writeFileAtomic(p.file, p.buf); } catch {}
    }
    if (wsWritten && wsPlan.raw) {
      try { writeFileAtomic(wsFile, wsPlan.raw); } catch {}
    }
    cleanupTemps();
    const msg = e && e.message ? e.message : String(e);
    if (e && e.code === 'DSH_TOOL_CANCELLED') fail('操作已取消（已回滚）');
    fail('remap 失败并已尝试回滚: ' + msg);
  }

  writeResult(opts['result-file'], {
    ok: true, dryRun: false, dshHome: home,
    workspacesUpdated: wsPlan.count,
    sessionsScanned: logFiles.length,
    sessionsChanged: changedCount,
    sessionsMoved: appliedMoves.length,
    map, warnings, changed: changedOut, moved: movedOut.map((m) => ({ sessionId: m.sessionId, from: m.from, to: m.to, wouldMove: false })),
  });
}

// ---------------------------------------------------------------------------
// cleanup-attachments
// ---------------------------------------------------------------------------

function sha256File(file) {
  const fd = fs.openSync(file, 'r');
  try {
    const h = crypto.createHash('sha256');
    const chunk = Buffer.allocUnsafe(1 << 20);
    for (;;) {
      const n = fs.readSync(fd, chunk, 0, chunk.length, null);
      if (n <= 0) break;
      h.update(chunk.subarray(0, n));
    }
    return h.digest('hex');
  } finally {
    try { fs.closeSync(fd); } catch {}
  }
}

// Strict session-log reader for cleanup: ANY read/decompress/JSON failure aborts the cleanup.
function readSessionLogStrict(file) {
  const refuse = (detail) => fail('会话日志解析失败，拒绝清理: ' + file + (detail ? '（' + detail + '）' : ''));
  let buf;
  try { buf = fs.readFileSync(file); } catch (e) { refuse('无法读取: ' + e.message); }
  let text;
  if (isZstdBuffer(buf)) {
    let frames;
    try { frames = scanZstdFrames(buf); } catch (e) { refuse('zstd 帧无效: ' + e.message); }
    if (frames.length === 0) refuse('空的 zstd 日志');
    const chunks = [];
    for (const f of frames) {
      try { chunks.push(zlib.zstdDecompressSync(buf.subarray(f.start, f.end))); }
      catch (e) { refuse('zstd 解压失败: ' + e.message); }
    }
    try { text = Buffer.concat(chunks).toString('utf8'); } catch (e) { refuse('UTF-8 解码失败: ' + e.message); }
  } else if (/\.zstd$/i.test(file)) {
    refuse('不是有效的 zstd 帧');
  } else {
    text = buf.toString('utf8');
  }
  const lines = text.split('\n');
  const events = [];
  let header = null;
  for (let i = 0; i < lines.length; i++) {
    let line = lines[i];
    if (line.endsWith('\r')) line = line.slice(0, -1);
    if (line.trim() === '') continue;
    let obj;
    try { obj = JSON.parse(line); } catch (e) { refuse('第 ' + (i + 1) + ' 行不是有效 JSON: ' + e.message); }
    if (!header) {
      if (!obj || typeof obj !== 'object' || Array.isArray(obj) || obj.type !== 'session' || typeof obj.id !== 'string' || obj.id.length === 0) refuse('首行不是有效的 session 头');
      header = obj;
    } else {
      events.push(obj);
    }
  }
  if (!header) refuse('没有会话头');
  return { header, events };
}

// Find every "sha256:<64 hex>" reference anywhere in a parsed JSON value.
function collectSha256HexDeep(value, out, depth) {
  if (depth > 64 || value == null) return;
  if (typeof value === 'string') {
    if (value.indexOf('sha256:') < 0) return;
    const re = /sha256:([0-9a-fA-F]{64})/g;
    let m;
    while ((m = re.exec(value)) !== null) out.add(m[1].toLowerCase());
    return;
  }
  if (Array.isArray(value)) {
    for (const v of value) collectSha256HexDeep(v, out, depth + 1);
    return;
  }
  if (typeof value === 'object') {
    for (const k of Object.keys(value)) collectSha256HexDeep(value[k], out, depth + 1);
  }
}

// Stream a file in 1 MiB chunks and add every 64-hex window (binary included) to `out`.
function scanFileHexInto(file, out, warnings) {
  let fd;
  try { fd = fs.openSync(file, 'r'); } catch (e) { warnings.push('无法打开文件，已跳过外部引用扫描: ' + file + ': ' + e.message); return false; }
  try {
    const chunkSize = 1 << 20;
    const buf = Buffer.allocUnsafe(chunkSize);
    let carry = '';
    for (;;) {
      checkCancelled();
      let n = 0;
      try { n = fs.readSync(fd, buf, 0, chunkSize, null); }
      catch (e) { warnings.push('读取文件失败，已跳过外部引用扫描: ' + file + ': ' + e.message); break; }
      if (n <= 0) break;
      const s = carry + buf.toString('latin1', 0, n);
      const re = /[0-9A-Fa-f]{64,}/g;
      let m;
      while ((m = re.exec(s)) !== null) {
        const run = m[0];
        for (let i = 0; i + 64 <= run.length; i++) out.add(run.slice(i, i + 64).toLowerCase());
      }
      carry = s.slice(-63);
    }
  } finally {
    try { fs.closeSync(fd); } catch {}
  }
  return true;
}

// Scan all regular files under <home> except excluded top-level dirs and any node_modules.
function scanExternalHex(home, warnings) {
  const out = new Set();
  let filesScanned = 0;
  const walk = (dir, depth) => {
    checkCancelled();
    let entries;
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); }
    catch (e) { warnings.push('无法读取目录，已跳过外部引用扫描: ' + dir + ': ' + e.message); return; }
    for (const ent of entries) {
      checkCancelled();
      if (ent.isDirectory()) {
        if (ent.name === 'node_modules') continue;
        if (depth === 0 && HELPER_EXCLUDED_HOME_DIRS.has(ent.name.toLowerCase())) continue;
        walk(path.join(dir, ent.name), depth + 1);
      } else if (ent.isFile()) {
        filesScanned++;
        scanFileHexInto(path.join(dir, ent.name), out, warnings);
      }
    }
  };
  walk(home, 0);
  return { hex: out, filesScanned };
}

// Enumerate candidate attachment files below <home>\attachments\v1.
function listAttachmentFiles(attachmentsRoot) {
  const out = [];
  const addFile = (abs, relParts, hex, kind) => {
    let st;
    try { st = fs.lstatSync(abs); } catch { return; }
    if (!st.isFile()) return;
    out.push({ abs, rel: relParts.join('/'), hex, kind, size: st.size });
  };
  for (const kind of ['objects', 'file-objects']) {
    const root = path.join(attachmentsRoot, kind);
    let buckets;
    try { buckets = fs.readdirSync(root, { withFileTypes: true }); } catch { continue; }
    for (const b of buckets) {
      if (!b.isDirectory()) continue;
      let names;
      try { names = fs.readdirSync(path.join(root, b.name), { withFileTypes: true }); } catch { continue; }
      for (const n of names) {
        if (!n.isFile()) continue;
        if (!/^[0-9a-fA-F]{64}$/.test(n.name)) continue;
        addFile(path.join(root, b.name, n.name), [kind, b.name, n.name], n.name.toLowerCase(), kind);
      }
    }
  }
  const filesRoot = path.join(attachmentsRoot, 'files');
  let aliasBuckets;
  try { aliasBuckets = fs.readdirSync(filesRoot, { withFileTypes: true }); } catch { aliasBuckets = []; }
  for (const b of aliasBuckets) {
    if (!b.isDirectory()) continue;
    let hexDirs;
    try { hexDirs = fs.readdirSync(path.join(filesRoot, b.name), { withFileTypes: true }); } catch { continue; }
    for (const hd of hexDirs) {
      if (!hd.isDirectory()) continue;
      if (!/^[0-9a-fA-F]{64}$/.test(hd.name)) continue;
      let names;
      try { names = fs.readdirSync(path.join(filesRoot, b.name, hd.name), { withFileTypes: true }); } catch { continue; }
      for (const n of names) {
        if (!n.isFile()) continue;
        addFile(path.join(filesRoot, b.name, hd.name, n.name), ['files', b.name, hd.name, n.name], hd.name.toLowerCase(), 'file-alias');
      }
    }
  }
  out.sort((a, b) => a.rel.localeCompare(b.rel));
  return out;
}

function defaultAttachmentBackupBase() {
  const local = process.env.LOCALAPPDATA;
  if (local && String(local).trim() !== '') return path.join(String(local), 'dsh-git-backup', 'backups');
  return os.tmpdir();
}

function commandCleanupAttachments(opts) {
  if (!opts['dsh-home']) fail('--dsh-home is required');
  const home = path.resolve(String(opts['dsh-home']));
  if (!pathIsDirectory(home)) fail('DSH_HOME does not exist: ' + home);
  const apply = !!opts['apply'];
  const attachmentsRoot = path.join(home, 'attachments', 'v1');
  const warnings = [];
  emitProgress(0, 'Scanning session logs...');
  checkCancelled();

  // ---- 1. Collect referenced hex from EVERY session log (strict parse) ----
  const sessionFiles = [];
  const sessionsRoot = path.join(home, 'sessions');
  if (pathIsDirectory(sessionsRoot)) walkFiles(sessionsRoot, sessionFiles);
  const logFiles = sessionFiles.filter((f) => SESSION_LOG_RE.test(path.basename(f))).sort();
  const sessionHex = new Set();
  for (let i = 0; i < logFiles.length; i++) {
    checkCancelled();
    const file = logFiles[i];
    const log = readSessionLogStrict(file);
    const images = new Map();
    const files = new Map();
    collectAttachmentRefsFromEvents(log.events, images, files, log.header.id);
    for (const rec of images.values()) {
      const id = rec && rec.ref ? rec.ref.attachmentId : null;
      if (typeof id === 'string') {
        const m = /^sha256:([0-9a-fA-F]{64})$/.exec(id);
        if (m) sessionHex.add(m[1].toLowerCase());
      }
    }
    for (const rec of files.values()) {
      const id = rec && rec.ref ? rec.ref.attachmentId : null;
      if (typeof id === 'string') {
        const m = /^sha256:([0-9a-fA-F]{64})$/.exec(id);
        if (m) sessionHex.add(m[1].toLowerCase());
      }
    }
    collectSha256HexDeep(log.header, sessionHex, 0);
    collectSha256HexDeep(log.events, sessionHex, 0);
    emitProgress(logFiles.length ? Math.round((i + 1) / logFiles.length * 40) : 40, 'Scanning session logs...');
  }
  if (logFiles.length === 0) warnings.push('sessions 目录下没有找到会话日志');

  // ---- 2. External references: any 64-hex string in the rest of DSH_HOME ----
  emitProgress(40, 'Scanning external references...');
  const external = scanExternalHex(home, warnings);
  const referenced = new Set(sessionHex);
  for (const h of external.hex) referenced.add(h);

  // ---- 3. Candidate files under attachments\v1 ----
  emitProgress(65, 'Enumerating attachment files...');
  if (!pathIsDirectory(attachmentsRoot)) warnings.push('未找到附件目录 attachments\\v1');
  const all = listAttachmentFiles(attachmentsRoot);
  const unreferenced = [];
  let referencedCount = 0;
  let unreferencedBytes = 0;
  for (const f of all) {
    if (referenced.has(f.hex)) referencedCount++;
    else { unreferenced.push(f); unreferencedBytes += f.size; }
  }

  const sortedRefs = Array.from(referenced).sort();
  const refSummary = {
    referencedHexCount: referenced.size,
    referencedCount,
    totalFiles: all.length,
    referencedHexDigest: sha256Hex(Buffer.from(sortedRefs.join('\n'), 'utf8')),
    referencedHexSample: sortedRefs.slice(0, 20),
    sessionReferencedHexCount: sessionHex.size,
    externalReferencedHexCount: external.hex.size,
    sessionsScanned: logFiles.length,
    externalFilesScanned: external.filesScanned,
    externalHexFound: external.hex.size,
  };

  let backupDir = '';
  let manifestPath = '';
  let removedCount = 0;
  let removedBytes = 0;
  let removedEmptyDirs = 0;

  if (apply && unreferenced.length > 0) {
    checkCancelled();
    const base = opts['backup-dir'] ? path.resolve(String(opts['backup-dir'])) : defaultAttachmentBackupBase();
    const homeKey = winPathKey(home);
    const baseKey = winPathKey(base);
    if (baseKey === homeKey
      || isPathInside(home, base) || isPathInside(base, home)
      || isPathInside(attachmentsRoot, base) || isPathInside(base, attachmentsRoot)) {
      fail('--backup-dir 必须位于 DSH_HOME 之外，且不能与附件目录重叠: ' + base);
    }
    let stage = '';
    try {
      fs.mkdirSync(base, { recursive: true });
      if (!fs.statSync(base).isDirectory()) fail('备份根路径不是目录: ' + base);
      const stampName = localStamp();
      stage = path.join(base, 'attachment-cleanup', stampName);
      let suffix = 1;
      while (fs.existsSync(stage)) stage = path.join(base, 'attachment-cleanup', `${stampName}-${suffix++}`);
      fs.mkdirSync(stage, { recursive: true });
    } catch (e) {
      fail('无法创建附件清理备份目录，未删除任何文件: ' + (e && e.message ? e.message : String(e)));
    }
    backupDir = stage;
    manifestPath = path.join(stage, 'cleanup-manifest.json');
    const manifestObj = {
      format: 'dsh-attachment-cleanup-backup',
      schemaVersion: 1,
      type: 'attachment-cleanup',
      createdAt: nowIso(),
      dshHome: home,
      attachmentsDir: attachmentsRoot,
      files: [],
      totals: { totalFiles: all.length, referencedCount, unreferencedCount: unreferenced.length, unreferencedBytes },
      references: refSummary,
      applied: false,
      deleted: false,
      removedCount: 0,
      removedBytes: 0,
      removedEmptyDirs: 0,
    };

    // ---- 4. Back up every unreferenced file (verify hashes) BEFORE deleting ----
    emitProgress(70, 'Backing up unreferenced attachments...');
    try {
      for (const f of unreferenced) {
        checkCancelled();
        const srcHash = sha256File(f.abs);
        if (srcHash !== f.hex) warnings.push('文件内容哈希与文件名不一致（仍按文件名判定）: ' + f.rel);
        const dest = path.join(stage, ...f.rel.split('/'));
        if (!isPathInside(stage, dest)) fail('备份路径越界: ' + f.rel);
        fs.mkdirSync(path.dirname(dest), { recursive: true });
        fs.copyFileSync(f.abs, dest);
        const destStat = fs.statSync(dest);
        const destHash = sha256File(dest);
        if (destStat.size !== f.size || destHash !== srcHash) fail('备份校验失败: ' + f.rel);
        manifestObj.files.push({ rel: f.rel, size: f.size, hex: f.hex, kind: f.kind, attachmentId: 'sha256:' + f.hex, sha256: srcHash });
      }
      fs.writeFileSync(manifestPath, JSON.stringify(manifestObj, null, 2) + '\n', 'utf8');
      // Re-verify the manifest is readable on disk.
      const check = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
      if (!check || check.files.length !== unreferenced.length) fail('cleanup-manifest.json 校验失败');
    } catch (e) {
      if (e && e.code === 'DSH_TOOL_CANCELLED') {
        try { fs.rmSync(stage, { recursive: true, force: true }); } catch {}
        fail('操作已取消（未删除任何附件）');
      }
      try { fs.rmSync(stage, { recursive: true, force: true }); } catch {}
      fail('备份未引用附件失败，未删除任何文件: ' + (e && e.message ? e.message : String(e)));
    }

    // ---- 5. Delete originals (restore from backup if anything fails) ----
    emitProgress(85, 'Deleting unreferenced attachments...');
    const emptyCandidates = new Set();
    for (const f of unreferenced) {
      let d = path.dirname(f.abs);
      while (isPathInside(attachmentsRoot, d) && winPathKey(d) !== winPathKey(attachmentsRoot)) {
        emptyCandidates.add(d);
        const up = path.dirname(d);
        if (up === d) break;
        d = up;
      }
    }
    const emptyDirsSorted = Array.from(emptyCandidates).sort((a, b) => b.length - a.length);
    const removedFiles = [];
    try {
      for (const f of unreferenced) {
        checkCancelled();
        fs.unlinkSync(f.abs);
        removedFiles.push(f);
        removedCount++;
        removedBytes += f.size;
      }
      for (const d of emptyDirsSorted) {
        try { fs.rmdirSync(d); removedEmptyDirs++; } catch { /* not empty or already gone */ }
      }
      manifestObj.applied = true;
      manifestObj.deleted = true;
      manifestObj.deletedAt = nowIso();
      manifestObj.removedCount = removedCount;
      manifestObj.removedBytes = removedBytes;
      manifestObj.removedEmptyDirs = removedEmptyDirs;
      try { fs.writeFileSync(manifestPath, JSON.stringify(manifestObj, null, 2) + '\n', 'utf8'); }
      catch (e) { warnings.push('删除完成，但更新 cleanup-manifest.json 状态失败: ' + e.message); }
    } catch (e) {
      // Restore everything from the verified backup copy.
      let restored = 0;
      for (const f of unreferenced) {
        try {
          if (fs.existsSync(f.abs)) continue;
          const src = path.join(stage, ...f.rel.split('/'));
          fs.mkdirSync(path.dirname(f.abs), { recursive: true });
          fs.copyFileSync(src, f.abs);
          restored++;
        } catch {}
      }
      removedCount = 0;
      removedBytes = 0;
      removedEmptyDirs = 0;
      try {
        manifestObj.applied = false;
        manifestObj.deleted = false;
        manifestObj.failedAt = nowIso();
        manifestObj.error = e && e.message ? e.message : String(e);
        manifestObj.restoredFromBackup = restored;
        fs.writeFileSync(manifestPath, JSON.stringify(manifestObj, null, 2) + '\n', 'utf8');
      } catch {}
      if (e && e.code === 'DSH_TOOL_CANCELLED') fail('操作已取消（已从备份恢复被删除的附件）');
      fail('删除未引用附件失败，已尝试从备份恢复: ' + (e && e.message ? e.message : String(e)));
    }
  }

  emitProgress(100, apply ? 'Attachment cleanup complete' : 'Attachment cleanup preview complete');
  writeResult(opts['result-file'], {
    ok: true,
    apply,
    dryRun: !apply,
    dshHome: home,
    attachmentsDir: attachmentsRoot,
    totalFiles: all.length,
    referencedCount,
    unreferencedCount: unreferenced.length,
    unreferencedBytes,
    referencedHexCount: referenced.size,
    sessionsScanned: logFiles.length,
    externalFilesScanned: external.filesScanned,
    externalHexFound: external.hex.size,
    sampleUnreferenced: unreferenced.slice(0, 20).map((f) => f.rel),
    unreferencedFiles: unreferenced.map((f) => ({ rel: f.rel, size: f.size, hex: f.hex, kind: f.kind })),
    backupDir,
    manifestPath,
    removedCount,
    removedBytes,
    removedEmptyDirs,
    warnings,
  });
}

function main() {
  const { command, opts } = parseArgs(process.argv.slice(2));
  const resultFile = opts['result-file'];
  try {
    if (!command || command === 'help' || command === '--help') fail('usage: dsh-session-helper.js list|list-bundle|export|import|delete|list-backups|restore-backup|remap|cleanup-attachments [options]');
    if (command === 'list') commandList(opts);
    else if (command === 'list-bundle') commandListBundle(opts);
    else if (command === 'export') commandExport(opts);
    else if (command === 'import') commandImport(opts);
    else if (command === 'delete') commandDelete(opts);
    else if (command === 'list-backups') commandListBackups(opts);
    else if (command === 'restore-backup') commandRestoreBackup(opts);
    else if (command === 'remap') commandRemap(opts);
    else if (command === 'cleanup-attachments') commandCleanupAttachments(opts);
    else fail('unknown command: ' + command);
  } catch (e) {
    const message = e && e.message ? e.message : String(e);
    try { writeResult(resultFile, { ok: false, error: message, command: command || '' }); } catch {}
    try { process.stderr.write('dsh-session-helper: ' + message + '\n'); } catch {}
    process.exitCode = 1;
  }
}

if (require.main === module) main();

module.exports = { encodeSegment, projectKey, scanZstdFrames };
