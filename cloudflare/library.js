// The caller authenticates the request and enforces the read-only token policy.
export const MAX_FILE_BYTES = 95 * 1024 * 1024;
const PART_BYTES = 5 * 1024 * 1024;
const ROOT = 'openwalkthrough/v1/';
const INDEX = ROOT + 'index/';
const CONTENT = ROOT + 'content/';
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', {fatal: true});
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const tag = sha => `"${sha}"`;
const scanKey = id => `${INDEX}${id}/`;
const fileKey = (id, name) => `${scanKey(id)}files/${encodeURIComponent(name)}`;
const fileInfo = record => ({name: record.name, size: record.size, sha256: record.sha256});
const json = (value, status = 200, headers = {}) => Response.json(value, {status, headers});

class RequestError extends Error {
  constructor(status, message, headers = {}) { super(message); this.status = status; this.headers = headers; }
}
function fail(status, message, headers) { throw new RequestError(status, message, headers); }
function missing() { fail(404, 'scan or file not found'); }
function invalid() { fail(400, 'invalid identifier, title or filename'); }
function stale() { fail(412, 'file version has changed'); }
function conflict() { fail(409, 'name already exists with different content'); }
function method(allowed) { fail(405, 'method not allowed', {Allow: allowed}); }
function tooLarge() { fail(413, 'file exceeds server limit'); }
function quotedAsDisposition(name) {
  const utf8 = encodeURIComponent(name).replace(/['()*]/g, c => '%' + c.charCodeAt(0).toString(16).toUpperCase());
  return `attachment; filename*=UTF-8''${utf8}`;
}
function mime(name) {
  const types = {glb: 'model/gltf-binary', gltf: 'model/gltf+json', json: 'application/json', pdf: 'application/pdf',
    jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', webp: 'image/webp'};
  const ext = name.split('.').pop().toLowerCase();
  return Object.hasOwn(types, ext) ? types[ext] : 'application/octet-stream';
}
function validatedName(raw) {
  let name;
  try { name = decodeURIComponent(raw); } catch { invalid(); }
  if (!name || name.trim() !== name || name.startsWith('.') || name.endsWith('.') ||
      /[\\/:*?"<>|\p{Cc}]/u.test(name) || encoder.encode(name).length > 240) invalid();
  return name;
}
async function readCreateBody(req) {
  if (!req.body) invalid();
  const reader = req.body.getReader();
  const decoder = new TextDecoder('utf-8', {fatal: true});
  let text = '', size = 0;
  try {
    for (;;) {
      const {value, done} = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > 4096) { await reader.cancel(); invalid(); }
      text += decoder.decode(value, {stream: true});
    }
    const input = JSON.parse(text + decoder.decode());
    if (!input || Array.isArray(input) || typeof input !== 'object' ||
        Object.keys(input).some(k => k !== 'id' && k !== 'title') || typeof input.title !== 'string' ||
        (input.id !== undefined && typeof input.id !== 'string')) invalid();
    const title = input.title.trim();
    const id = input.id ? input.id.toLowerCase() : crypto.randomUUID();
    if (!uuid.test(id) || !title || encoder.encode(title).length > 512 || /\p{Cc}/u.test(title)) invalid();
    return {id, title};
  } catch { invalid(); } finally { reader.releaseLock(); }
}

// Only index records are listed. Blob contents live in separate immutable keys.
// Conservatively keep both a JSON body and listing metadata for each small record.
function recordFromMetadata(metadata) {
  // R2 user metadata may be exposed as HTTP headers. Keep its wire form ASCII.
  // The JSON fallback reads initial development records written without encoding.
  const value = metadata?.record;
  if (typeof value !== 'string') throw new Error('Missing library metadata');
  const text = value.startsWith('{') ? value : decoder.decode(Uint8Array.from(atob(value), x => x.charCodeAt(0)));
  return JSON.parse(text);
}
async function* indexEntries(bucket, prefix) {
  let cursor;
  do {
    const page = await bucket.list({prefix, cursor, include: ['customMetadata']});
    for (const item of page.objects) {
      yield {key: item.key, record: recordFromMetadata(item.customMetadata)};
    }
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
}
async function getIndex(bucket, key) {
  const obj = await bucket.head(key);
  return obj ? {etag: obj.httpEtag, record: recordFromMetadata(obj.customMetadata)} : null;
}
function putIndex(bucket, key, record, oldETag = null) {
  const body = JSON.stringify(record);
  const condition = oldETag ? {'If-Match': oldETag} : {'If-None-Match': '*'};
  const value = btoa(String.fromCharCode(...encoder.encode(body)));
  return bucket.put(key, body, {onlyIf: new Headers(condition), customMetadata: {record: value}});
}
function sortFiles(files) {
  // Go compares UTF-8 bytes, which agrees with scalar value order for valid UTF-8.
  // JS compares UTF-16 code units, putting some supplementary characters first.
  return files.map(file => ({file, bytes: encoder.encode(file.name)})).sort((a, b) => {
    for (let i = 0; i < Math.min(a.bytes.length, b.bytes.length); i++) {
      if (a.bytes[i] !== b.bytes[i]) return a.bytes[i] - b.bytes[i];
    }
    return a.bytes.length - b.bytes.length;
  }).map(entry => entry.file);
}
async function scanDetail(bucket, id, info) {
  if (!info) info = (await getIndex(bucket, scanKey(id) + 'scan'))?.record;
  if (!info) missing();
  const files = [];
  for await (const item of indexEntries(bucket, scanKey(id) + 'files/')) files.push(fileInfo(item.record));
  return {...info, files: sortFiles(files)};
}
async function listScans(bucket) {
  const scans = new Map();
  for await (const {key, record} of indexEntries(bucket, INDEX)) {
    const [id, type] = key.slice(INDEX.length).split('/');
    let entry = scans.get(id);
    if (!entry) { entry = {id, files: []}; scans.set(id, entry); }
    if (type === 'scan') entry.title = record.title;
    else if (type === 'files') entry.files.push(fileInfo(record));
  }
  return [...scans.values()].filter(s => s.title !== undefined).map(s => ({...s, files: sortFiles(s.files)}));
}

// Multipart upload provides a fixed upper memory bound even without Content-Length.
// Publish only after R2 has accepted all bytes and the incremental digest is final.
async function writeBlob(req, bucket) {
  const declared = req.headers.get('Content-Length');
  if (declared !== null && !/^\d+$/.test(declared)) fail(400, 'invalid Content-Length');
  if (declared !== null && Number(declared) > MAX_FILE_BYTES) tooLarge();
  const key = CONTENT + crypto.randomUUID();
  const digest = new crypto.DigestStream('SHA-256');
  const writer = digest.getWriter();
  const reader = req.body?.getReader();
  let buffer = new Uint8Array(declared === null ? PART_BYTES : Math.min(PART_BYTES, Number(declared)));
  let used = 0, size = 0, upload, complete = false;
  const parts = [];
  try {
    while (reader) {
      const {value, done} = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > MAX_FILE_BYTES) tooLarge();
      if (declared !== null && size > Number(declared)) fail(400, 'body exceeds declared size');
      await writer.write(value);
      for (let off = 0; off < value.byteLength;) {
        if (used === PART_BYTES) {
          if (!upload) upload = await bucket.createMultipartUpload(key);
          parts.push(await upload.uploadPart(parts.length + 1, buffer));
          used = 0;
        }
        const count = Math.min(buffer.length - used, value.byteLength - off);
        buffer.set(value.subarray(off, off + count), used);
        off += count;
        used += count;
      }
    }
    if (declared !== null && size !== Number(declared)) fail(400, 'incomplete body');
    await writer.close();
    const sha256 = Array.from(new Uint8Array(await digest.digest), b => b.toString(16).padStart(2, '0')).join('');
    if (upload) {
      parts.push(await upload.uploadPart(parts.length + 1, buffer.subarray(0, used)));
      await upload.complete(parts);
    } else {
      await bucket.put(key, buffer.subarray(0, used), {sha256});
    }
    complete = true;
    return {key, size, sha256};
  } finally {
    if (!complete) {
      if (reader) await reader.cancel().catch(() => {});
      // Closing a failed hash pipeline settles both promises even if storage failed.
      await writer.close().catch(() => {});
      if (upload) await upload.abort().catch(() => {});
    }
    reader?.releaseLock();
    writer.releaseLock();
    buffer = null;
  }
}
function checkWrite(req, old) {
  const match = req.headers.get('If-Match');
  if ((req.headers.get('If-None-Match') === '*' && old) || (match && (!old || match !== tag(old.sha256)))) stale();
}
async function putFile(req, bucket, id, name) {
  if (!await bucket.head(scanKey(id) + 'scan')) missing();
  const index = fileKey(id, name);
  let prior = await getIndex(bucket, index);
  checkWrite(req, prior?.record);
  const blob = await writeBlob(req, bucket);
  const record = {name, ...blob};
  let safeToDelete = true;
  try {
    for (let retry = 0; retry < 5; retry++) {
      checkWrite(req, prior?.record);
      if (prior?.record.sha256 === record.sha256) return json(fileInfo(prior.record), 200, {ETag: tag(record.sha256)});
      if (prior && !req.headers.get('If-Match')) conflict();
      // If R2 reports a transport error, commit outcome is unknown. Retain the
      // immutable blob to avoid breaking a pointer that may already have committed.
      safeToDelete = false;
      const saved = await putIndex(bucket, index, record, prior?.etag);
      if (saved) return json(fileInfo(record), prior ? 200 : 201, {ETag: tag(record.sha256)});
      safeToDelete = true;
      prior = await getIndex(bucket, index);
    }
    fail(503, 'concurrent library update; retry upload');
  } finally {
    if (safeToDelete) await bucket.delete(blob.key);
  }
}
function readRange(value, size) {
  const m = /^bytes=(\d*)-(\d*)$/.exec(value);
  const invalidRange = () => fail(416, 'unsatisfiable byte range', {'Content-Range': `bytes */${size}`});
  if (!m || (!m[1] && !m[2]) || !size) invalidRange();
  const offset = m[1] ? Number(m[1]) : Math.max(0, size - Number(m[2]));
  const last = m[1] && m[2] ? Math.min(size - 1, Number(m[2])) : size - 1;
  if (offset > last || offset >= size) invalidRange();
  return {offset, length: last - offset + 1};
}
async function readFile(req, bucket, id, name) {
  const meta = await getIndex(bucket, fileKey(id, name));
  if (!meta) missing();
  const {record} = meta;
  const etag = tag(record.sha256);
  const headers = new Headers({ETag: etag, 'Accept-Ranges': 'bytes', 'Content-Type': mime(name),
    'Content-Disposition': quotedAsDisposition(name), 'Content-Security-Policy': "sandbox; default-src 'none'"});
  const matches = (v, weak) => v?.split(',').some(raw => {
    const t = raw.trim(); return t === '*' || (weak ? t.replace(/^W\//, '') : t) === etag;
  });
  if (req.headers.has('If-Match') && !matches(req.headers.get('If-Match'), false)) stale();
  if (matches(req.headers.get('If-None-Match'), true)) return new Response(null, {status: 304, headers});
  const rawRange = req.headers.get('Range'), ifRange = req.headers.get('If-Range');
  const range = rawRange && (!ifRange || ifRange === etag) ? readRange(rawRange, record.size) : undefined;
  headers.set('Content-Length', String(range?.length ?? record.size));
  if (range) headers.set('Content-Range', `bytes ${range.offset}-${range.offset + range.length - 1}/${record.size}`);
  let body = null;
  if (req.method === 'GET') {
    const obj = await bucket.get(record.key, range ? {range} : undefined);
    if (!obj) throw new Error('Library object unavailable');
    body = obj.body;
  }
  return new Response(body, {headers, status: range ? 206 : 200});
}
export async function libraryRequest(request, env) {
  try {
    const route = /^\/api\/v1\/scans(?:\/([^/]+)(?:\/files\/([^/]+))?)?$/.exec(new URL(request.url).pathname);
    if (!route) missing();
    const bucket = env.LIBRARY;
    if (!route[1] && request.method === 'POST') {
      const input = await readCreateBody(request);
      const key = scanKey(input.id) + 'scan';
      const prior = await getIndex(bucket, key);
      const created = !prior && await putIndex(bucket, key, input);
      const existing = prior?.record ?? (created ? input : (await getIndex(bucket, key))?.record);
      if (!existing) throw new Error('Library scan unavailable');
      if (existing.title !== input.title) conflict();
      return json(created ? {...input, files: []} : await scanDetail(bucket, input.id, existing), created ? 201 : 200,
        {Location: '/api/v1/scans/' + input.id});
    }
    const reading = request.method === 'GET' || request.method === 'HEAD';
    let value;
    if (!route[1]) {
      if (!reading) method('GET, HEAD, POST');
      value = {scans: await listScans(bucket)};
    } else {
      const id = route[1].toLowerCase();
      if (!uuid.test(id)) invalid();
      if (route[2] !== undefined) {
        const name = validatedName(route[2]);
        if (request.method === 'PUT') return await putFile(request, bucket, id, name);
        if (reading) return await readFile(request, bucket, id, name);
        method('GET, HEAD, PUT');
      }
      if (!reading) method('GET, HEAD');
      value = await scanDetail(bucket, id);
    }
    return request.method === 'HEAD' ? new Response(null, {headers: {'Content-Type': 'application/json'}}) : json(value);
  } catch (err) {
    if (err instanceof RequestError) return json({error: err.message}, err.status, err.headers);
    if (err?.status === 429 || /(?:\b429\b|too many requests|rate.?limit)/i.test(err?.message ?? '')) {
      return json({error: 'storage is busy; retry the request'}, 503, {'Retry-After': '1'});
    }
    return json({error: 'library storage unavailable'}, 500);
  }
}
