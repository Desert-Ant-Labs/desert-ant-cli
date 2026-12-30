/* Semantic file-type icons for the Files inspector browser (Swarm macOS style). */

const svg = (paths) =>
  `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${paths}</svg>`;

export const FILE_ICONS = {
  search: svg(`<circle cx="11" cy="11" r="7"/><path d="M20 20l-4.2-4.2"/>`),
  markdown: svg(`<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><path d="M14 2v6h6"/><path d="M8 13h8"/><path d="M8 17h5"/>`),
  code: svg(`<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><path d="M14 2v6h6"/><path d="m10 13-2 2 2 2"/><path d="m14 13 2 2-2 2"/>`),
  image: svg(`<rect x="3" y="4" width="18" height="16" rx="2"/><circle cx="9" cy="10" r="1.5"/><path d="m21 15-5-5-8 8"/>`),
  media: svg(`<rect x="3" y="5" width="18" height="14" rx="2"/><polygon points="10,9 16,12 10,15" fill="currentColor" stroke="none"/>`),
  doc: svg(`<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><path d="M14 2v6h6"/>`),
};

const CODE_EXTS = new Set([
  "swift", "js", "mjs", "cjs", "ts", "tsx", "jsx", "py", "rb", "rs", "go",
  "c", "h", "cpp", "hpp", "java", "kt", "sh", "bash", "zsh", "css", "scss",
  "html", "htm", "json", "yml", "yaml", "toml", "sql", "xml",
]);

export function fileIconMeta(filePath, kind = "text") {
  const name = String(filePath || "");
  const ext = name.includes(".") ? name.split(".").pop().toLowerCase() : "";
  if (kind === "image" || /^(png|jpe?g|webp|gif|svg|avif|heic)$/.test(ext)) {
    return { svg: FILE_ICONS.image, cls: "is-media" };
  }
  if (kind === "audio" || kind === "video" || /^(mp3|wav|m4a|mp4|mov|webm)$/.test(ext)) {
    return { svg: FILE_ICONS.media, cls: "is-media" };
  }
  if (ext === "md" || ext === "markdown" || ext === "mdx" || ext === "txt") {
    return { svg: FILE_ICONS.markdown, cls: "is-md" };
  }
  if (CODE_EXTS.has(ext)) {
    return { svg: FILE_ICONS.code, cls: "is-code" };
  }
  return { svg: FILE_ICONS.doc, cls: "" };
}

export function splitFilePath(fullPath) {
  const p = String(fullPath || "");
  const slash = p.lastIndexOf("/");
  if (slash === -1) return { name: p, dir: "" };
  return { name: p.slice(slash + 1), dir: p.slice(0, slash) };
}
