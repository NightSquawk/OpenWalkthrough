import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import {
  filenameProblem,
  filesPath,
  formatSize,
  kind,
  loopback,
  safeServer,
  sortAssets,
} from "../src/library.js";

test("file types, previews and safe file paths", () => {
  assert.equal(kind("room.GLB"), "model");
  assert.equal(kind("layout.PDF"), "pdf");
  assert.equal(kind("web.html"), "file");
  assert.equal(kind("image.svg"), "file");
  assert.equal(filesPath("a b", "x#/?.glb"), "/a%20b/files/x%23%2F%3F.glb");
  assert.deepEqual(
    sortAssets(
      ["Room.obj", "Floor plan.pdf", "photo.jpg", "Room.glb"].map((name) => ({
        name,
      })),
    ).map((x) => x.name),
    ["Room.glb", "Room.obj", "Floor plan.pdf", "photo.jpg"],
  );
  assert.match(filenameProblem([{ name: "a" }, { name: "a" }]), /distinct/);
  assert.equal(filenameProblem([{ name: "a" }, { name: "b" }]), "");
  assert.equal(formatSize(1024), "1 KB");
});
test("address navigation accepts bare origins, excludes injected credentials and paths", () => {
  assert.equal(
    safeServer("https://example.org:8234").origin,
    "https://example.org:8234",
  );
  for (const input of [
    "http://server.example/",
    "http://192.0.2.1/",
    "file:///tmp",
    "javascript:alert(1)",
    "https://user:pass@host",
    "https://host/p",
    "https://host/?pass=x",
    "https://host/#token",
  ])
    assert.throws(() => safeServer(input));
  assert.ok(loopback("127.0.0.1"));
  assert.ok(loopback("[::1]"));
  assert.ok(!loopback("127.0.0.1.example.com"));
});
test("included fictional model is self-contained binary glTF; plan is a PDF", async () => {
  const model = await readFile(
    new URL("../public/example/Living room.glb", import.meta.url),
  );
  assert.equal(model.toString("ascii", 0, 4), "glTF");
  assert.equal(model.readUInt32LE(8), model.length);
  const json = JSON.parse(
    model.toString("utf8", 20, 20 + model.readUInt32LE(12)),
  );
  assert.ok(json.nodes.length > 40);
  assert.equal(json.buffers[0].uri, undefined);
  const pdf = await readFile(
    new URL("../public/example/Floor plan.pdf", import.meta.url),
  );
  assert.ok(pdf.toString().startsWith("%PDF-"));
});
