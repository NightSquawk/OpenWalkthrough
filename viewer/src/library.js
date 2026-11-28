export function kind(name) {
  const ext = name.toLowerCase().split(".").pop();
  if (["glb", "obj", "ply"].includes(ext)) return "model";
  if (ext === "pdf") return "pdf";
  if (["jpg", "jpeg", "png", "webp", "gif", "avif"].includes(ext))
    return "photo";
  return "file";
}
export const typeNames = {
  model: "3D model",
  photo: "Photo",
  pdf: "PDF document",
  file: "File",
};
export const kindIcons = {
  model: "box",
  photo: "photo",
  pdf: "plan",
  file: "file",
};
export function formatSize(bytes) {
  if (!Number.isFinite(bytes) || bytes < 0) return "Size unknown";
  if (bytes < 1024) return `${bytes} B`;
  const index = Math.min(3, Math.floor(Math.log(bytes) / Math.log(1024)));
  return `${Number((bytes / 1024 ** index).toFixed(1))} ${["B", "KB", "MB", "GB"][index]}`;
}
export function sortAssets(files) {
  const priority = (f) =>
    ({ glb: 0, obj: 1, ply: 2, pdf: 3 })[
      f.name.toLowerCase().split(".").pop()
    ] ?? (kind(f.name) === "photo" ? 4 : 5);
  return [...files].sort(
    (a, b) =>
      priority(a) - priority(b) ||
      a.name.localeCompare(b.name, undefined, { numeric: true }),
  );
}
export function safeServer(value) {
  const u = new URL(value);
  if (
    u.username ||
    u.password ||
    u.search ||
    u.hash ||
    !["http:", "https:"].includes(u.protocol) ||
    u.pathname !== "/"
  )
    throw Error(
      "Enter an HTTP or HTTPS server origin without a path or credentials.",
    );
  if (u.protocol !== "https:" && !loopback(u.hostname))
    throw Error("Use HTTPS for a remote library. HTTP is supported on loopback only.");
  return u;
}
export function loopback(host) {
  return (
    host === "localhost" ||
    host === "[::1]" ||
    /^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(host)
  );
}
export async function api(path, token, options = {}) {
  safeServer(location.origin);
  const headers = new Headers(options.headers);
  headers.set("Authorization", `Bearer ${token}`);
  const response = await fetch("/api/v1/scans" + path, {
    ...options,
    headers,
    redirect: "error",
    credentials: "omit",
    cache: "no-store",
  });
  if (!response.ok)
    throw Error(
      response.status === 401 || response.status === 403
        ? "Access denied. Check the server token."
        : `Request failed (${response.status}).`,
    );
  return response;
}
export function filesPath(id, name) {
  return `/${encodeURIComponent(id)}/files/${encodeURIComponent(name)}`;
}
export function filenameProblem(files) {
  const seen = new Set();
  for (const { name } of files) {
    if (seen.has(name))
      return `There are two files named “${name}”. Choose distinct file names to upload.`;
    seen.add(name);
  }
  return "";
}
