// Run against `wrangler dev --local` with a disposable persistence directory.
// Use `node --env-file=/private/path/test.env cloudflare/test-library.mjs` for test credentials.
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';

const base = new URL(process.env.WALKTHROUGH_TEST_URL);
assert.ok(['127.0.0.1', '[::1]', 'localhost'].includes(base.hostname) && base.protocol === 'http:' &&
  base.href === `${base.origin}/`, 'WALKTHROUGH_TEST_URL must be a loopback HTTP origin');
const writer = process.env.WALKTHROUGH_TOKEN;
const reader = process.env.WALKTHROUGH_READ_TOKEN;
const scans = '/api/v1/scans';
const title = 'Synthetic walkthrough';
const id = randomUUID();
const scan = `${scans}/${id}`;
const metadata = (name, bytes) => ({ name, size: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') });

async function request(path, { method = 'GET', token, body, headers = {} } = {}) {
  const response = await fetch(new URL(path, base), {
    method, redirect: 'error', signal: AbortSignal.timeout(30000), body,
    ...(body instanceof ReadableStream ? { duplex: 'half' } : {}),
    headers: { ...headers, ...(token ? { Authorization: `Bearer ${token}` } : {}) },
  });
  const bytes = Buffer.from(await response.arrayBuffer());
  return { status: response.status, headers: response.headers, bytes, json: () => JSON.parse(bytes) };
}

async function expect(status, path, options = {}) {
  const response = await request(path, options);
  const allowed = Array.isArray(status) ? status : [status];
  assert.ok(allowed.includes(response.status), `${options.method ?? 'GET'} ${path} returned ${response.status}, expected ${allowed.join(' or ')}`);
  return response;
}

function create(data, token = writer) {
  return { method: 'POST', token, headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(data) };
}
function upload(body, headers = {}, token = writer) {
  return { method: 'PUT', token, headers: { 'Content-Type': 'application/octet-stream', ...headers }, body };
}

function checkAPIResponse(response) {
  assert.doesNotMatch(response.headers.get('content-type') ?? '', /text\/html/i, 'Reserved route returned HTML');
  assert.doesNotMatch(response.bytes.subarray(0, 256).toString(), /<html|<!doctype html/i, 'Reserved route returned the viewer');
}

async function checkViewer() {
  const index = await expect(200, '/');
  assert.match(index.headers.get('content-type') ?? '', /text\/html/i);
  const html = index.bytes.toString();
  assert.match(html, /<title>OpenWalkthrough[^<]*<\/title>/i);
  assert.deepEqual((await expect(200, '/?workspace=shared')).bytes, index.bytes);
  const references = [...html.matchAll(/(?:src|href)=["']([^"']+)["']/g)].map(match => match[1]);
  const assets = references.filter(path => /\.(?:css|js)(?:$|\?)/i.test(path));
  assert.ok(assets.some(path => path.includes('.css')) && assets.some(path => path.includes('.js')), 'Missing viewer JS or stylesheet');
  for (const path of new Set(assets)) {
    assert.equal(new URL(path, base).origin, base.origin, 'Expected bundled asset');
    const r = await expect(200, path);
    assert.match(r.headers.get('content-type') ?? '', path.includes('.css') ? /text\/css/i : /javascript/i);
    assert.ok(r.bytes.length > 0);
  }
  const glb = (await expect(200, '/example/Living%20room.glb')).bytes;
  assert.equal(glb.toString('ascii', 0, 4), 'glTF');
  const plan = (await expect(200, '/example/Floor%20plan.pdf')).bytes;
  assert.equal(plan.toString('ascii', 0, 5), '%PDF-');
  return glb;
}

async function checkUnconfigured() {
  // A configured reader by itself must not enable the library if write credentials are missing or invalid.
  for (const token of new Set([undefined, reader, 'synthetic-bearer'])) {
    for (const [path, options] of [[scans, { token }], [scans, { ...create({ id, title }), token }]]) {
      checkAPIResponse(await expect(503, path, options));
    }
  }
  console.log('Unconfigured Worker served the viewer and kept library reads and writes closed.');
}

async function checkLibrary(glb) {
  assert.ok(writer && reader && writer !== reader, 'Provide separate, ephemeral WALKTHROUGH_TOKEN and WALKTHROUGH_READ_TOKEN');
  for (const token of [undefined, 'synthetic-unknown-token']) {
    checkAPIResponse(await expect(401, scans, { token }));
    checkAPIResponse(await expect(401, scans, { ...create({ id, title }), token }));
  }
  checkAPIResponse(await expect(401, scans, create({ id, title }, reader)));
  checkAPIResponse(await expect(403, scans, { token: reader, headers: { Origin: 'https://foreign.example' } }));
  const index = await expect(200, scans, { token: reader, headers: { Origin: base.origin } });
  assert.ok(Array.isArray(index.json().scans));
  assert.match(index.headers.get('cache-control') ?? '', /no-store/i);
  for (const path of ['/api', '/api/v1/absent', '/mcp', '/mcp/absent']) {
    // POST a deliberately invalid MCP request; a valid MCP GET may open a persistent event stream.
    const options = path === '/mcp' ? create({}) : {};
    for (const token of [undefined, reader]) {
      const r = await expect([400, 401, 403, 404, 405, 406, 415, 501], path, { ...options, token });
      checkAPIResponse(r);
    }
  }
  checkAPIResponse(await expect(404, scan, { token: reader }));
  const fresh = await expect(201, scans, create({ id, title }));
  assert.deepEqual(fresh.json(), { id, title, files: [] });
  assert.deepEqual((await expect(200, scans, create({ id, title }))).json(), fresh.json());
  await expect(409, scans, create({ id, title: 'Conflicting synthetic title' }));

  const name = 'Synthetic room + Δ.glb';
  const file = `${scan}/files/${encodeURIComponent(name)}`;
  const original = metadata(name, glb);
  const etag = `"${original.sha256}"`;
  await expect(401, file, upload(glb, {}, reader));
  await expect([400, 404], `${scan}/files/invalid%2Fname`, upload(glb));
  const added = await expect(201, file, upload(glb, { 'Content-Type': 'model/gltf-binary' }));
  assert.deepEqual(added.json(), original);
  assert.equal(added.headers.get('etag'), etag);
  assert.deepEqual((await expect(200, file, upload(glb))).json(), original);
  await expect(412, file, upload(glb, { 'If-None-Match': '*' }));
  await expect(412, file, upload(glb, { 'If-Match': '"stale"' }));
  await expect(409, file, upload('synthetic different bytes'));

  const readFile = { token: reader };
  const contents = await expect(200, file, readFile);
  assert.deepEqual(metadata(name, contents.bytes), original);
  assert.match(contents.headers.get('content-type') ?? '', /model\/gltf-binary/i);
  assert.equal(contents.headers.get('etag'), etag);
  const head = await expect(200, file, { ...readFile, method: 'HEAD' });
  assert.equal(head.bytes.length, 0);
  assert.equal(head.headers.get('content-length'), String(glb.length));
  assert.equal(head.headers.get('etag'), etag);
  const part = await expect(206, file, { ...readFile, headers: { Range: 'bytes=4-19' } });
  assert.equal(part.headers.get('content-range'), `bytes 4-19/${glb.length}`);
  assert.deepEqual(part.bytes, glb.subarray(4, 20));
  const cached = await expect(304, file, { ...readFile, headers: { 'If-None-Match': etag } });
  assert.equal(cached.bytes.length, 0);

  // Exercise an unknown-length native-style upload across the R2 multipart boundary.
  const multipartName = 'Synthetic camera archive.bin';
  const multipartFile = `${scan}/files/${encodeURIComponent(multipartName)}`;
  const firstPart = Buffer.alloc(5 * 1024 * 1024, 0x42);
  const tail = Buffer.from('part boundary');
  const archive = Buffer.concat([firstPart, tail]);
  const stream = new ReadableStream({ start(controller) {
    controller.enqueue(firstPart); controller.enqueue(tail); controller.close();
  } });
  const multipart = await expect(201, multipartFile, upload(stream));
  assert.deepEqual(multipart.json(), metadata(multipartName, archive));
  const archiveRead = await expect(200, multipartFile, readFile);
  assert.deepEqual(metadata(multipartName, archiveRead.bytes), metadata(multipartName, archive));
  const crossPart = await expect(206, multipartFile, { ...readFile, headers: { Range: `bytes=${firstPart.length - 2}-` } });
  assert.deepEqual(crossPart.bytes, archive.subarray(firstPart.length - 2));

  const raceName = 'Inspection note.txt';
  const raceFile = `${scan}/files/${encodeURIComponent(raceName)}`;
  const notes = [Buffer.from('Synthetic note A'), Buffer.from('Synthetic note B')];
  const adds = await Promise.all(notes.map(data => request(raceFile, upload(data))));
  assert.deepEqual(adds.map(r => r.status).sort(), [201, 409], 'One conflicting upload must win');
  const winner = notes[adds.findIndex(r => r.status === 201)];
  assert.deepEqual((await expect(200, raceFile, readFile)).bytes, winner);
  const revisions = [Buffer.from('Synthetic revision A'), Buffer.from('Synthetic revision B')];
  const previous = `"${metadata(raceName, winner).sha256}"`;
  const replace = await Promise.all(revisions.map(bytes => request(raceFile, upload(bytes, { 'If-Match': previous }))));
  assert.deepEqual(replace.map(r => r.status).sort(), [200, 412], 'One conditional replacement must win');
  const revision = revisions[replace.findIndex(r => r.status === 200)];
  assert.deepEqual((await expect(200, raceFile, readFile)).bytes, revision);

  // Concurrent uploads of different files in the same scan must both survive in its manifest.
  const attachments = ['Room labels.json', 'Plan notes.json'].map(name => ({
    name, bytes: Buffer.from(JSON.stringify({ synthetic: name })),
  }));
  await Promise.all(attachments.map(({ name, bytes }) =>
    expect(201, `${scan}/files/${encodeURIComponent(name)}`, upload(bytes))));

  const manifest = (await expect(200, scan, readFile)).json();
  assert.equal(manifest.id, id);
  assert.equal(manifest.title, title);
  assert.equal(manifest.files.length, 3 + attachments.length);
  assert.deepEqual(manifest.files.find(f => f.name === multipartName), metadata(multipartName, archive));
  for (const { name, bytes } of attachments) {
    assert.deepEqual(manifest.files.find(f => f.name === name), metadata(name, bytes));
  }
  assert.deepEqual(manifest.files.find(f => f.name === name), original);
  assert.deepEqual(manifest.files.find(f => f.name === raceName), metadata(raceName, revision));
  const inventory = (await expect(200, scans, readFile)).json().scans;
  assert.deepEqual(inventory.find(row => row.id === id), manifest);
  console.log('Worker viewer, route isolation, roles, native scan sync, ranges and concurrent replacements passed.');
}

const glb = await checkViewer();
const mode = process.env.WALKTHROUGH_TEST_MODE ?? 'configured';
assert.ok(['unconfigured', 'configured'].includes(mode), 'Invalid WALKTHROUGH_TEST_MODE');
if (mode === 'unconfigured') await checkUnconfigured();
else await checkLibrary(glb);
