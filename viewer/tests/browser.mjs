import { chromium } from "playwright-core";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { resolve, extname } from "node:path";
const dist = fileURLToPath(new URL("../dist/", import.meta.url));
const binary = await readFile(resolve(dist, "example/Living room.glb"));
const pdf = await readFile(resolve(dist, "example/Floor plan.pdf"));
const png = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADUlEQVR4nGNgYPgPAAEDAQAIicLsAAAAAElFTkSuQmCC",
  "base64",
);
const port = "http://127.0.0.1:8347";
const browser = await chromium.launch({
  executablePath: process.env.CHROMIUM_PATH || undefined,
  headless: true,
  args: [
    "--enable-unsafe-swiftshader",
    "--use-angle=swiftshader",
    "--ignore-gpu-blocklist",
  ],
});
try {
  const ctx = await browser.newContext({
    viewport: { width: 1366, height: 868 },
  });
  const page = await ctx.newPage();
  const errors = [],
    external = [],
    uploads = [];
  page.on("pageerror", (e) => errors.push(e.message));
  const rows = [
    {
      id: "test-1",
      title: "Shared inspection",
      files: [{ name: "Room.glb", size: binary.length }],
    },
  ];
  const files = new Map([["test-1/Room.glb", binary]]);
  await ctx.route("**/*", async (route) => {
    const req = route.request(),
      url = new URL(req.url());
    if (url.protocol === "blob:" || url.protocol === "data:")
      return route.continue();
    if (url.origin !== port) {
      external.push(url.origin);
      return route.abort();
    }
    if (url.pathname.startsWith("/api/v1/scans")) {
      assert.equal(
        req.headers().authorization,
        "Bearer only-for-synthetic-fixture",
      );
      const [_, id, filename] =
        url.pathname.match(/^\/api\/v1\/scans(?:\/([^/]+)\/files\/(.+))?$/) ||
        [];
      if (req.method() === "POST") {
        const scan = { id: "test-upload", ...req.postDataJSON(), files: [] };
        rows.unshift(scan);
        return route.fulfill({ status: 201, json: scan });
      }
      if (id) {
        const k = `${id}/${decodeURIComponent(filename)}`;
        if (req.method() === "PUT") {
          uploads.push(k);
          const bytes = req.postDataBuffer();
          files.set(k, bytes);
          rows
            .find((r) => r.id === id)
            .files.push({
              name: decodeURIComponent(filename),
              size: bytes.length,
            });
          return route.fulfill({ status: 204 });
        }
        return route.fulfill({ body: files.get(k) });
      }
      return route.fulfill({ json: { scans: rows } });
    }
    if (url.pathname === "/desktop/session")
      return route.fulfill({ status: 404, body: "" });
    const path =
      decodeURIComponent(url.pathname).replace(/^\//, "") || "index.html";
    const contentType = {
      ".mjs": "text/javascript",
      ".js": "text/javascript",
      ".css": "text/css",
      ".html": "text/html",
      ".glb": "model/gltf-binary",
      ".pdf": "application/pdf",
      ".woff2": "font/woff2",
    }[extname(path)];
    try {
      return await route.fulfill({
        contentType,
        body: await readFile(resolve(dist, path)),
      });
    } catch {
      return route.fulfill({ status: 404, body: "" });
    }
  });
  await page.goto(port);
  await page.getByRole("button", { name: "Orbit", exact: true }).waitFor();
  const canvas = page.getByLabel("Interactive 3D model");
  await canvas.waitFor();
  const gl = await canvas.evaluate((c) => ({
    w: c.width,
    h: c.height,
    webgl: !!c.getContext("webgl2"),
  }));
  assert.ok(gl.w > 500 && gl.h > 300 && gl.webgl);
  const shotA = await canvas.screenshot();
  await page.getByRole("button", { name: "Zoom in", exact: true }).click();
  const shotB = await canvas.screenshot();
  assert.ok(!shotA.equals(shotB), "Zoom must change rendered geometry");
  await page.getByRole("button", { name: "Fit view", exact: true }).click();
  if (process.env.VIEWER_SCREENSHOT_DIR)
    await page.screenshot({
      path: resolve(process.env.VIEWER_SCREENSHOT_DIR, "desktop.png"),
    });
  await page.getByRole("button", { name: "Pan", exact: true }).click();
  assert.equal(
    await page
      .getByRole("button", { name: "Pan", exact: true })
      .getAttribute("aria-pressed"),
    "true",
  );
  await page.getByRole("button", { name: /Floor plan\.pdf/ }).click();
  await page.waitForFunction(() => {
    const c = document.querySelector(".pdf-canvas");
    return (
      c &&
      c.width > 400 &&
      c.getContext("2d").getImageData(10, 10, 1, 1).data[3] > 0
    );
  });
  await page.locator("#picker").setInputFiles([
    { name: "Inspection photo.png", mimeType: "image/png", buffer: png },
    { name: "layout.pdf", mimeType: "application/pdf", buffer: pdf },
  ]);
  await page.getByRole("button", { name: /Inspection photo\.png/ }).click();
  await page.getByRole("img", { name: "Inspection photo.png" }).waitFor();
  await page
    .getByRole("button", { name: "Shared library", exact: true })
    .click();
  await page
    .getByLabel("Access token", { exact: true })
    .fill("only-for-synthetic-fixture");
  await page.getByRole("button", { name: "Connect to this server" }).click();
  await page.getByRole("heading", { name: "Shared inspection" }).waitFor();
  await canvas.waitFor();
  await page
    .getByRole("button", { name: "Local workspace", exact: true })
    .click();
  await page.getByRole("button", { name: "Upload to library" }).click();
  await page.getByLabel("Walkthrough name").fill("Synthetic checkout");
  await page.getByRole("button", { name: "Upload files", exact: true }).click();
  await page.getByRole("heading", { name: "Synthetic checkout" }).waitFor();
  assert.equal(uploads.length, 2);
  // Connecting from Upload must preserve the chosen local files until confirmation.
  await page.getByRole("button", { name: "Disconnect", exact: true }).click();
  await page.getByRole("button", { name: "Upload to library" }).click();
  await page
    .getByLabel("Access token", { exact: true })
    .fill("only-for-synthetic-fixture");
  await page.getByRole("button", { name: "Connect to this server" }).click();
  await page.getByRole("heading", { name: "Upload walkthrough" }).waitFor();
  assert.equal(uploads.length, 2);
  await page.getByRole("button", { name: "Cancel upload" }).click();
  await page.setViewportSize({ width: 390, height: 844 });
  await page.getByRole("button", { name: "Show navigation" }).click();
  await page
    .getByRole("button", { name: "Local workspace", exact: true })
    .click();
  await page.getByRole("button", { name: "Show navigation" }).click();
  await page.getByRole("button", { name: "Living room", exact: true }).click();
  await canvas.waitFor();
  assert.equal(
    await page.evaluate(
      () => document.documentElement.scrollWidth <= innerWidth,
    ),
    true,
  );
  if (process.env.VIEWER_SCREENSHOT_DIR)
    await page.screenshot({
      path: resolve(process.env.VIEWER_SCREENSHOT_DIR, "phone.png"),
    });
  assert.deepEqual(errors, []);
  assert.deepEqual(external, []);
  console.log(
    "Desktop/mobile preview, WebGL controls, PDF, local photo, shared read/upload and offline asset checks passed.",
  );
} finally {
  await browser.close();
}
