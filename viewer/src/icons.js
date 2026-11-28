const paths = {
  box: '<path d="m3 7 9-5 9 5v10l-9 5-9-5zM3 7l9 5 9-5m-9 5v10"/>',
  folder: '<path d="M3 7V5h6l2 2h10v12H3z"/>',
  "folder-plus": '<path d="M3 8V5h6l2 2h10v12H3zM12 10v6m-3-3h6"/>',
  server:
    '<rect x="3" y="3" width="18" height="7" rx="2"/><rect x="3" y="14" width="18" height="7" rx="2"/><path d="M7 6.5h.01m0 11h.01"/>',
  right: '<path d="m9 6 6 6-6 6"/>',
  left: '<path d="m15 6-6 6 6 6"/>',
  close: '<path d="m6 6 12 12M18 6 6 18"/>',
  menu: '<path d="M3 6h18M3 12h18M3 18h18"/>',
  expand: '<path d="M3 9V3h6m6 0h6v6m0 6v6h-6m-6 0H3v-6"/>',
  file: '<path d="M6 2h8l4 4v16H6zM14 2v5h4"/>',
  photo:
    '<rect x="3" y="3" width="18" height="18" rx="2"/><circle cx="8" cy="8" r="1"/><path d="m4 17 5-5 4 4 3-4 5 6"/>',
  plan: '<path d="M3 3h18v18H3zM12 3v8m0 5v5M3 12h6m7 0h5"/>',
  upload: '<path d="M12 16V3m-5 5 5-5 5 5M3 16v5h18v-5"/>',
  download: '<path d="M12 3v13m-5-5 5 5 5-5M3 17v4h18v-4"/>',
  mouse: '<rect x="6" y="2" width="12" height="20" rx="6"/><path d="M12 6v4"/>',
  orbit:
    '<ellipse cx="12" cy="12" rx="10" ry="5" transform="rotate(-22 12 12)"/><circle cx="12" cy="12" r="2"/>',
  pan: '<path d="M12 2v20m-4-16 4-4 4 4m0 12-4 4-4-4M2 12h20m-4-4 4 4-4 4M6 16l-4-4 4-4"/>',
  plus: '<path d="M12 5v14M5 12h14"/>',
  minus: '<path d="M5 12h14"/>',
  fit: '<path d="M3 8V3h5m8 0h5v5m0 8v5h-5m-8 0H3v-5"/><circle cx="12" cy="12" r="2"/>',
  external: '<path d="M14 3h7v7m0-7-10 10m-1-8H4v15h15v-6"/>',
  check: '<path d="m4 12 5 5L20 6"/>',
  home: '<path d="m2 10 10-8 10 8m-3-2v13H5V8m5 13v-8h4v8"/>',
};
export function icon(name) {
  const span = document.createElement("span");
  span.className = "glyph";
  span.setAttribute("aria-hidden", "true");
  span.innerHTML = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round">${paths[name] || paths.file}</svg>`;
  return span;
}
export function applyIcons(root = document) {
  root
    .querySelectorAll("[data-icon]")
    .forEach((e) => e.replaceChildren(icon(e.dataset.icon)));
}
