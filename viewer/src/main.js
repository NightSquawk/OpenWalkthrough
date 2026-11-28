import "./style.css";
import "./desktop.js";
import { applyIcons, icon } from "./icons.js";
import {
  api,
  filesPath,
  filenameProblem,
  formatSize,
  kind,
  kindIcons,
  safeServer,
  sortAssets,
  typeNames,
} from "./library.js";

const $ = (id) => document.getElementById(id);
const create = (tag, text, cls) => {
  const node = document.createElement(tag);
  if (text !== undefined) node.textContent = text;
  if (cls) node.className = cls;
  return node;
};
applyIcons();
const sampleSizes = __EXAMPLE_SIZES__;
const example = {
  id: "example",
  title: "Living room",
  source: "example",
  files: ["Living room.glb", "Floor plan.pdf"].map((name, i) => ({
    name,
    size: sampleSizes[i],
    url: new URL(`example/${encodeURIComponent(name)}`, document.baseURI).href,
  })),
};
let token = "",
  sharedScans = [],
  mode = "local",
  current = example,
  preview,
  blobPromise,
  uploadSession,
  uploadAfterAuth = false,
  uploadBusy = false,
  selectionEpoch = 0,
  authEpoch = 0,
  localScans = [];
function announce(text) {
  const el = $("message");
  el.textContent = text;
  el.hidden = !text;
}
function dialog(id) {
  const el = $(id);
  if (!el.open) el.showModal();
}
function showConnection(forUpload = false) {
  uploadAfterAuth = forUpload;
  $("server-name").textContent = location.host;
  $("server-url").value = location.origin;
  $("auth-error").textContent = "";
  $("token").value = "";
  dialog("connect");
}
function hideRail() {
  document.body.classList.remove("nav-open");
}
$("open-nav").onclick = () => document.body.classList.add("nav-open");
$("close-nav").onclick = hideRail;
$("scrim").onclick = hideRail;
$("local-nav").onclick = () => {
  hideRail();
  setMode("local");
  setScan(localScans[0] || example);
};
$("shared-nav").onclick = async () => {
  hideRail();
  if (token) await refreshShared();
  else showConnection();
};
$("connection").onclick = () => {
  if (token) {
    signOut();
    return;
  }
  showConnection();
};
$("dismiss").onclick = () => $("connect").close();
$("open-server").onclick = () => {
  try {
    const url = safeServer($("server-url").value);
    if (url.origin === location.origin) {
      $("token").focus();
      return;
    }
    url.searchParams.set("workspace", "shared");
    location.assign(url.href);
  } catch (error) {
    $("auth-error").textContent = error.message;
  }
};
$("auth").onsubmit = async (event) => {
  event.preventDefault();
  const entered = $("token").value.trim();
  const version = ++authEpoch;
  try {
    if (safeServer($("server-url").value).origin !== location.origin)
      throw Error("Open the selected server before entering its token.");
    if (!entered) throw Error("Enter an access token to connect.");
    const result = await (await api("", entered)).json();
    if (!Array.isArray(result.scans))
      throw Error(
        "This address is not serving a walkthrough library. Open your server address first.",
      );
    if (version !== authEpoch || !$("connect").open) return;
    token = entered;
    sharedScans = normalizeScans(result.scans);
    $("token").value = "";
    $("connect").close();
    $("connection-name").textContent = "Disconnect";
    $("connection").classList.add("online");
    announce("");
    if (uploadAfterAuth) {
      uploadAfterAuth = false;
      openUpload();
    } else {
      setMode("shared");
      setScan(sharedScans[0] || null);
    }
  } catch (error) {
    if (version === authEpoch)
      $("auth-error").textContent =
        error.name === "SyntaxError"
          ? "Open the address of your self-hosted server first."
          : error.message;
  }
};
$("connect").addEventListener("close", () => {
  ++authEpoch;
  $("token").value = "";
});
function signOut() {
  ++authEpoch;
  token = "";
  sharedScans = [];
  uploadSession = null;
  $("connection-name").textContent = "Connect to server";
  $("connection").classList.remove("online");
  setMode("local");
  setScan(localScans[0] || example);
  announce("Disconnected from the shared library.");
}
function normalizeScans(scans) {
  return scans
    .filter((s) => typeof s.id === "string" && Array.isArray(s.files))
    .map((s) => ({
      ...s,
      title: s.title || "Untitled walkthrough",
      source: "shared",
    }));
}
async function refreshShared(preferred) {
  const auth = token;
  if (!auth) return;
  try {
    const data = await (await api("", auth)).json();
    if (token !== auth) return;
    sharedScans = normalizeScans(data.scans);
    setMode("shared");
    setScan(
      sharedScans.find((s) => s.id === preferred) || sharedScans[0] || null,
    );
    announce("");
  } catch (error) {
    if (token === auth) announce(error.message);
  }
}
function setMode(value) {
  mode = value;
  const local = value === "local";
  $("local-nav").classList.toggle("active", local);
  $("shared-nav").classList.toggle("active", !local);
  $("breadcrumb").textContent = local ? "Local workspace" : "Shared library";
}
function drawList() {
  const list = $("scans");
  list.replaceChildren();
  const entries = mode === "shared" ? sharedScans : [...localScans, example];
  if (!entries.length)
    list.append(create("p", "No walkthroughs yet.", "rail-empty"));
  for (const scan of entries) {
    const b = create("button", undefined, "scan-item");
    if (scan === current) b.setAttribute("aria-current", "true");
    b.append(
      icon(scan.source === "example" ? "home" : "folder"),
      create("span", scan.title),
    );
    b.onclick = () => {
      hideRail();
      setScan(scan);
    };
    list.append(b);
  }
}
$("import").onclick = () => $("picker").click();
$("picker").onchange = (e) => {
  openFiles(e.target.files);
  e.target.value = "";
};
function openFiles(fileList) {
  const files = sortAssets(
    Array.from(fileList || [], (file) => ({
      name: file.name,
      size: file.size,
      file,
    })),
  );
  if (!files.length) return;
  const first = files[0].name.replace(/\.[^.]+$/, "");
  const item = {
    id: crypto.randomUUID?.() || String(Date.now()),
    title: first || "Local walkthrough",
    files,
    source: "local",
  };
  localScans.unshift(item);
  setMode("local");
  setScan(item);
  announce("");
}
addEventListener("dragover", (e) => {
  if (e.dataTransfer?.types.includes("Files")) e.preventDefault();
});
addEventListener("drop", (e) => {
  if (!e.dataTransfer?.files.length || document.querySelector("dialog[open]"))
    return;
  e.preventDefault();
  openFiles(e.dataTransfer.files);
});
function setScan(scan) {
  ++selectionEpoch;
  announce("");
  current = scan;
  uploadSession = null;
  drawList();
  $("source").textContent =
    {
      example: "Example walkthrough",
      local: "Local walkthrough",
      shared: "Shared walkthrough",
    }[scan?.source] || "Shared library";
  $("title").textContent = scan?.title || "Your walkthroughs";
  $("share").hidden = scan?.source !== "local";
  $("file-count").textContent = String(scan?.files.length || 0);
  const files = sortAssets(scan?.files || []);
  $("assets").replaceChildren();
  for (const asset of files) {
    const b = create("button", undefined, "asset");
    b.append(icon(kindIcons[kind(asset.name)]));
    const text = create("span", undefined, "asset-text");
    text.append(
      create("strong", asset.name),
      create(
        "small",
        `${typeNames[kind(asset.name)]} · ${formatSize(asset.size)}`,
      ),
    );
    b.append(text);
    b.onclick = () => selectAsset(asset, b);
    $("assets").append(b);
  }
  if (files.length) selectAsset(files[0], $("assets").firstElementChild);
  else {
    preview?.abort();
    $("toolbar").replaceChildren();
    $("details").replaceChildren();
    $("preview-kind").textContent = "Preview";
    $("type-icon").replaceChildren(icon("folder"));
    $("hint").textContent =
      "Open local files or upload a walkthrough to your server.";
    $("stage").replaceChildren(
      empty(
        "folder",
        scan ? "No files in this walkthrough" : "Your shared library is empty",
      ),
    );
  }
}
function empty(symbol, text) {
  const box = create("div", undefined, "empty");
  box.append(icon(symbol), create("p", text));
  return box;
}
function loadAsset(scan, asset, signal) {
  if (asset.file) return Promise.resolve(asset.file);
  if (scan.source === "example")
    return fetch(asset.url, { signal }).then((r) => {
      if (!r.ok) throw Error("Example asset unavailable.");
      return r.blob();
    });
  return api(filesPath(scan.id, asset.name), token, { signal }).then((r) =>
    r.blob(),
  );
}
function detail(label, value) {
  const line = create("div", undefined, "detail-row");
  line.append(create("span", label), create("span", value));
  $("details").append(line);
}
function group() {
  const group = create("div", undefined, "tool-group");
  $("toolbar").append(group);
  return group;
}
function tool(label, symbol, run, parent = group(), withText = false) {
  const b = create("button", undefined, "tool");
  b.title = label;
  b.setAttribute("aria-label", label);
  b.append(icon(symbol));
  if (withText) b.append(create("span", label));
  b.onclick = run;
  parent.append(b);
  return b;
}
async function selectAsset(asset, button) {
  const scan = current;
  const epoch = ++selectionEpoch;
  preview?.abort();
  const controller = new AbortController();
  preview = controller;
  const signal = controller.signal;
  for (const row of $("assets").children)
    row.setAttribute("aria-current", String(row === button));
  const stage = $("stage"),
    fileKind = kind(asset.name),
    ext = asset.name.split(".").pop().toLowerCase();
  $("type-icon").replaceChildren(icon(kindIcons[fileKind]));
  $("preview-kind").textContent = typeNames[fileKind];
  $("toolbar").replaceChildren();
  $("details").replaceChildren(create("h3", "File details"));
  detail("Format", ext.toUpperCase());
  detail("Size", formatSize(asset.size));
  detail(
    "Source",
    {
      local: "This device",
      example: "Built-in example",
      shared: "Shared library",
    }[scan.source],
  );
  const download = create("button", undefined, "download");
  download.append(icon("download"), document.createTextNode("Save file"));
  $("details").append(download);
  blobPromise = null;
  const obtain = () =>
    (blobPromise ??= loadAsset(scan, asset, signal).catch((error) => {
      if (epoch === selectionEpoch) blobPromise = null;
      throw error;
    }));
  const nativeAndroid = typeof window.openWalkthroughSave === "function";
  const mobilePreview =
    nativeAndroid ||
    matchMedia("(pointer: coarse) and (max-width: 900px)").matches;
  download.onclick = async () => {
    if (nativeAndroid && asset.size > 512 * 1024 * 1024) {
      announce(
        "Android can save up to 512 MiB at a time. Open the shared library on a desktop to download this file.",
      );
      return;
    }
    try {
      const blob = await obtain();
      if (epoch === selectionEpoch) saveFile(blob, asset.name);
    } catch (error) {
      if (!signal.aborted) announce(error.message);
    }
  };
  $("hint").textContent = {
    model: matchMedia("(pointer: coarse)").matches
      ? "Drag to orbit · Pinch to zoom"
      : "Drag to orbit · Scroll or pinch to zoom",
    pdf: "Use the page controls to navigate the document",
    photo: "Inspect the original photo",
    file: "Save this file to open it in another application",
  }[fileKind];
  if (fileKind === "file") {
    stage.replaceChildren(empty("file", "This file is available to save."));
    return;
  }
  if (mobilePreview && asset.size > 128 * 1024 * 1024) {
    stage.replaceChildren(
      empty(
        kindIcons[fileKind],
        "This file is larger than the 128 MiB mobile preview limit. Open it on a desktop to inspect it.",
      ),
    );
    return;
  }
  stage.replaceChildren(empty(kindIcons[fileKind], "Opening preview…"));
  try {
    const blob = await obtain();
    if (signal.aborted) return;
    const context = {
      blob,
      ext,
      stage,
      tool,
      group,
      info: (k, v) => {
        if (!signal.aborted) detail(k, v);
      },
      signal,
    };
    if (fileKind === "model") {
      const { showModel } = await import("./model.js");
      if (!signal.aborted) await showModel(context);
    } else if (fileKind === "pdf") {
      const { showPDF } = await import("./pdf.js");
      if (!signal.aborted) await showPDF(context);
    } else {
      const image = new Image(),
        url = URL.createObjectURL(blob);
      signal.addEventListener("abort", () => URL.revokeObjectURL(url), {
        once: true,
      });
      image.alt = asset.name;
      image.src = url;
      await image.decode();
      if (signal.aborted) return;
      stage.replaceChildren(image);
      detail("Dimensions", `${image.naturalWidth} × ${image.naturalHeight}`);
    }
  } catch (error) {
    if (!signal.aborted) {
      stage.replaceChildren(
        empty(
          kindIcons[fileKind],
          error?.message ||
            "Preview unavailable. Save the file to open it in another application.",
        ),
      );
      $("toolbar").replaceChildren();
    }
  }
}
function saveFile(blob, name) {
  if (typeof window.openWalkthroughSave === "function") {
    window.openWalkthroughSave(blob, name);
    return;
  }
  const url = URL.createObjectURL(blob);
  const a = create("a");
  a.href = url;
  a.download = name;
  document.body.append(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 60000);
}
$("expand").onclick = () => {
  const el = $("viewport-shell");
  if (document.fullscreenElement) {
    document.exitFullscreen();
    return;
  }
  if (el.requestFullscreen) {
    el.requestFullscreen().catch(() => el.classList.toggle("expanded"));
  } else el.classList.toggle("expanded");
};
$("share").onclick = openUpload;
function openUpload() {
  if (!current || current.source !== "local") return;
  if (!token) {
    showConnection(true);
    return;
  }
  uploadSession ??= { source: current, uploaded: new Set(), id: null };
  $("upload-title").value = current.title;
  $("upload-title").disabled = !!uploadSession.id;
  $("upload-summary").textContent =
    `${current.files.length} files to ${location.host}.`;
  $("upload-files").replaceChildren(
    ...current.files.map((f) =>
      create("li", `${f.name} · ${formatSize(f.size)}`),
    ),
  );
  $("upload-result").textContent = filenameProblem(current.files);
  $("submit-upload").disabled = !!filenameProblem(current.files);
  dialog("upload");
}
$("cancel-upload").onclick = () => $("upload").close();
$("upload").addEventListener("cancel", (e) => {
  if (uploadBusy) e.preventDefault();
});
$("upload-form").onsubmit = async (e) => {
  e.preventDefault();
  if (uploadBusy || !uploadSession || !token) return;
  const pending = uploadSession;
  const title = $("upload-title").value.trim();
  if (!title) {
    $("upload-result").textContent = "Enter a walkthrough name.";
    return;
  }
  uploadBusy = true;
  $("cancel-upload").disabled = true;
  $("submit-upload").disabled = true;
  try {
    if (!pending.id) {
      const response = await api("", token, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ title }),
      });
      pending.id = (await response.json()).id;
      if (typeof pending.id !== "string")
        throw Error("The server did not return a walkthrough ID.");
      $("upload-title").disabled = true;
    }
    for (const file of pending.source.files) {
      if (pending.uploaded.has(file.name)) continue;
      $("upload-result").textContent =
        `Uploading ${file.name} (${pending.uploaded.size + 1} of ${pending.source.files.length})`;
      await api(filesPath(pending.id, file.name), token, {
        method: "PUT",
        body: file.file,
      });
      pending.uploaded.add(file.name);
    }
    $("upload").close();
    await refreshShared(pending.id);
    announce(`Uploaded ${pending.uploaded.size} files to the shared library.`);
  } catch (error) {
    $("upload-result").textContent =
      `${error.message} ${pending.uploaded.size} files saved. Retry to continue.`;
  } finally {
    uploadBusy = false;
    $("cancel-upload").disabled = false;
    $("submit-upload").disabled = false;
  }
};
setMode("local");
setScan(example);
if (new URLSearchParams(location.search).get("workspace") === "shared")
  showConnection();
