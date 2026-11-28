// Run against a disposable local `wrangler dev --local` R2 library.
import assert from 'node:assert/strict';
import {createHash, randomUUID} from 'node:crypto';
import {Client, StreamableHTTPClientTransport} from '@modelcontextprotocol/client';

const base = new URL(process.env.WALKTHROUGH_TEST_URL);
assert.ok(base.protocol === 'http:' && ['127.0.0.1', 'localhost', '[::1]'].includes(base.hostname) &&
  base.href === `${base.origin}/`, 'Use a disposable loopback HTTP library');
const writer = process.env.WALKTHROUGH_TOKEN;
const reader = process.env.WALKTHROUGH_READ_TOKEN;
assert.ok(reader && writer && reader !== writer, 'Set separate temporary write and read tokens');
const endpoint = new URL('/mcp', base);
const id = randomUUID();
const title = 'Synthetic MCP walkthrough';
const text = '{ "surface": "synthetic", "room": "浴室" }\n';
const fixtures = new Map([
  ['Plan + Δ (1)%25.json', Buffer.from(text)],
  ['Empty.jpg', Buffer.alloc(0)],
  ['Damaged.json', Buffer.from([0xff, 0x00, 0xfb])],
  ['Image.jpg', Buffer.from([0xff, 0xd8, 0x00, 0xfb, 0x09, 0xff, 0xd9])],
  ['At limit.bin', Buffer.alloc(4 * 1024 * 1024, 73)],
  ['Over limit.bin', Buffer.alloc(4 * 1024 * 1024 + 1)]
]);

async function write(path, method, body) {
  const response = await fetch(new URL(path, base), {
    method, body, redirect: 'error', headers: {Authorization: `Bearer ${writer}`,
      'Content-Type': method === 'POST' ? 'application/json' : 'application/octet-stream'}
  });
  assert.equal(response.status, 201);
  await response.arrayBuffer();
}
await write('/api/v1/scans', 'POST', JSON.stringify({id, title}));
for (const [name, bytes] of fixtures) {
  await write(`/api/v1/scans/${id}/files/${encodeURIComponent(name)}`, 'PUT', bytes);
}
assert.equal((await fetch(endpoint, {method: 'POST', redirect: 'error'})).status, 401);

for (const mode of ['legacy', 'auto']) {
  const client = new Client({name: 'local-worker-test', version: '1'}, {versionNegotiation: {mode}});
  const transport = new StreamableHTTPClientTransport(endpoint, {
    requestInit: {headers: {Authorization: `Bearer ${reader}`}, redirect: 'error'}
  });
  try {
    await client.connect(transport);
    assert.equal(transport.sessionId, undefined);
    if (mode === 'auto') assert.equal(client.getNegotiatedProtocolVersion(), '2026-07-28');
    const {tools} = await client.listTools();
    assert.deepEqual(tools.map(t => t.name).sort(), ['get_scan', 'list_scans']);
    assert.ok(tools.every(t => t.annotations.readOnlyHint && t.annotations.openWorldHint === false));
    assert.deepEqual((await client.listResources()).resources, []);
    const {resourceTemplates} = await client.listResourceTemplates();
    assert.deepEqual(resourceTemplates.map(t => [t.name, t.uriTemplate]), [
      ['scan_file', 'walkthrough://scans/{id}/files/{+name}']
    ]);
    const list = await client.callTool({name: 'list_scans', arguments: {}});
    assert.deepEqual(list.structuredContent.scans.find(s => s.id === id), {id, title, fileCount: fixtures.size});
    const scan = await client.callTool({name: 'get_scan', arguments: {id: id.toUpperCase()}});
    assert.equal(scan.structuredContent.id, id);
    assert.deepEqual(JSON.parse(scan.content[0].text), scan.structuredContent);
    assert.equal(scan.structuredContent.files.length, fixtures.size);
    for (const file of scan.structuredContent.files) {
      const bytes = fixtures.get(file.name);
      assert.equal(file.size, bytes.length);
      assert.equal(file.sha256, createHash('sha256').update(bytes).digest('hex'));
      if (file.name === 'Over limit.bin') {
        await assert.rejects(client.readResource({uri: file.uri}), /response limit/i);
        continue;
      }
      const {contents} = await client.readResource({uri: file.uri});
      assert.equal(contents.length, 1);
      assert.equal(contents[0].uri, file.uri);
      if (bytes.equals(Buffer.from(text))) {
        assert.equal(contents[0].mimeType, 'application/json');
        assert.equal(contents[0].text, text);
      } else {
        assert.deepEqual(Buffer.from(contents[0].blob, 'base64'), bytes);
      }
    }
    const invalid = await client.callTool({name: 'get_scan', arguments: {id: '../'}});
    assert.equal(invalid.isError, true);
    for (const name of ['Absent.json', '%2Fother', '%2Ehidden', '%252Fmissing']) {
      await assert.rejects(client.readResource({uri: `walkthrough://scans/${id}/files/${name}`}));
    }
    console.log(`Stateless ${mode} MCP discovery, tools, resource links, byte limits and read-only access passed.`);
  } finally {
    await client.close();
  }
}
