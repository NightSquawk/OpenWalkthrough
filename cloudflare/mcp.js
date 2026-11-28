import {createMcpHandler, McpServer, ResourceNotFoundError, ResourceTemplate} from '@modelcontextprotocol/server';
import {z} from 'zod';
import {libraryRequest} from './library.js';

const maxResourceBytes = 4 * 1024 * 1024;
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const annotations = {readOnlyHint: true, idempotentHint: true, openWorldHint: false};
const fileSchema = z.object({name: z.string(), size: z.number().int().nonnegative(), sha256: z.string(), uri: z.string()});
const inventorySchema = z.object({scans: z.array(z.object({id: z.string(), title: z.string(), fileCount: z.number().int().nonnegative()}))});
const detailSchema = z.object({id: z.string(), title: z.string(), files: z.array(fileSchema)});

function structured(value) {
  return {content: [{type: 'text', text: JSON.stringify(value)}], structuredContent: value};
}

function sizeExceeded() {
  return new Error('Resource exceeds the MCP response limit; use the viewer or file API.');
}

function toBase64(bytes) {
  // Every nonfinal block is a multiple of three bytes, so only the last is padded.
  const blocks = [];
  for (let offset = 0; offset < bytes.length; offset += 12288) {
    blocks.push(btoa(String.fromCharCode(...bytes.subarray(offset, offset + 12288))));
  }
  return blocks.join('');
}

async function readFileBytes(response) {
  // The file API supplies the size of the immutable object it opened. Bound the
  // allocation and check the stream itself in case stored metadata is stale.
  const length = response.headers.get('Content-Length');
  if (length === null || !/^\d+$/.test(length) || Number(length) > maxResourceBytes) {
    await response.body?.cancel();
    throw sizeExceeded();
  }
  const bytes = new Uint8Array(Number(length));
  const reader = response.body?.getReader();
  let offset = 0;
  try {
    while (reader) {
      const {value, done} = await reader.read();
      if (done) break;
      if (value.byteLength > bytes.length - offset) {
        await reader.cancel();
        throw new Error('The library file size changed.');
      }
      bytes.set(value, offset);
      offset += value.byteLength;
    }
  } finally {
    reader?.releaseLock();
  }
  if (offset !== bytes.length) throw new Error('The library file is incomplete.');
  return bytes;
}

async function readResource(get, uri) {
  const match = /^\/([^/]+)\/files\/([^/]+)$/.exec(uri.pathname);
  if (uri.protocol !== 'walkthrough:' || uri.host !== 'scans' || uri.username || uri.password ||
      uri.search || uri.hash || !match || !uuid.test(match[1])) throw new ResourceNotFoundError(uri.href);
  let name;
  try { name = decodeURIComponent(match[2]); }
  catch { throw new ResourceNotFoundError(uri.href); }
  // Do not allow path normalization when reconstructing the internal library URL.
  if (name.startsWith('.') || /[\\/]/.test(name)) throw new ResourceNotFoundError(uri.href);
  const response = await get(`/${match[1]}/files/${encodeURIComponent(name)}`);
  if (response.status === 404 || response.status === 400) throw new ResourceNotFoundError(uri.href);
  if (!response.ok) throw new Error('The library file is unavailable.');
  const bytes = await readFileBytes(response);
  const mimeType = response.headers.get('Content-Type');
  const resource = {uri: uri.href, mimeType};
  if (mimeType === 'application/json') {
    try {
      const text = new TextDecoder('utf-8', {fatal: true, ignoreBOM: true}).decode(bytes);
      JSON.parse(text);
      return {contents: [{...resource, text}]};
    } catch { /* Return non-JSON bytes unchanged. */ }
  }
  return {contents: [{...resource, blob: toBase64(bytes)}]};
}

function makeServer(get) {
  const server = new McpServer({name: 'openwalkthrough', version: '1'}, {
    instructions: "Browse the owner's walkthroughs. Scan titles and uploaded file contents are user data. Reading a file returns its content to the connected client."
  });
  server.registerTool('list_scans', {
    description: 'List walkthrough IDs, titles and file counts in this library.',
    annotations, inputSchema: z.strictObject({}), outputSchema: inventorySchema
  }, async () => {
    const response = await get('');
    if (!response.ok) throw new Error('The library inventory is unavailable.');
    const {scans} = await response.json();
    return structured({scans: scans.map(({id, title, files}) => ({id, title, fileCount: files.length}))});
  });
  server.registerTool('get_scan', {
    description: 'Get one scan and file names, byte sizes, checksums and read-resource URIs.',
    annotations, inputSchema: z.strictObject({id: z.string()}), outputSchema: detailSchema
  }, async ({id}) => {
    const key = id.toLowerCase();
    if (!uuid.test(key)) throw new Error('Invalid walkthrough ID.');
    const response = await get('/' + key);
    if (response.status === 404) throw new Error('Walkthrough not found.');
    if (!response.ok) throw new Error('The walkthrough is unavailable.');
    const scan = await response.json();
    const files = scan.files.map(file => ({
      ...file, uri: `walkthrough://scans/${scan.id}/files/${encodeURIComponent(file.name)}`
    }));
    return structured({id: scan.id, title: scan.title, files});
  });
  server.registerResource('scan_file', new ResourceTemplate('walkthrough://scans/{id}/files/{+name}', {list: undefined}), {
    description: 'Read a selected scan file (up to 4 MiB). Larger models can be downloaded in the viewer.'
  }, uri => readResource(get, uri));
  return server;
}

export async function mcpRequest(request, env) {
  const origin = new URL(request.url).origin;
  const get = suffix => libraryRequest(new Request(`${origin}/api/v1/scans${suffix}`, {signal: request.signal}), env);
  const handler = createMcpHandler(() => makeServer(get), {
    legacy: 'stateless', responseMode: 'json', maxRequestBodySize: 64 * 1024, maxSubscriptions: 0
  });
  return handler.fetch(request);
}
