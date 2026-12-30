/* ============================================================================
 * Split-pane Document & Diff Canvas for Web Chat.
 *
 * Writing-first, universal across Markdown, prose, and code:
 * - Markdown Preview (default for .md/.txt): Swarm-inspired editorial reading
 *   layout, YAML frontmatter properties grid, word count and reading time,
 *   changed-block highlights, syntax-highlighted code cards, and one-click
 *   paragraph/heading locking.
 * - Inline Editor: direct Markdown/text editing with Cmd+S save, automatic
 *   on-disk backup, and instant AGENTS.md reload.
 * - Diff view: unified hunks, dual line numbers, intraline word highlights,
 *   collapsible unchanged folds, and hunk navigation.
 * - Source / File view: full line-numbered text with changed-line gutter bars
 *   and click / Shift-click line-range locking.
 * - History view: durable on-disk snapshots with one-click non-destructive Restore.
 * - Workspace AGENTS.md: one-click setup from starter templates and live editing.
 * ============================================================================ */

import { renderMarkdown, escapeHTML } from "./markdown.js";
import { hydrateAll, compileDocument } from "../vendor/ant-canvas.esm.js";

function isHtmlFilename(path) {
  return /\.html?$/i.test(String(path || "").trim());
}

function supportsPreview(doc) {
  return Boolean(doc && (doc.isMarkdown || isHtmlFilename(doc.path)));
}

let cachedCanvasAssetsPromise = null;
function loadCanvasAssets() {
  if (!cachedCanvasAssetsPromise) {
    cachedCanvasAssetsPromise = Promise.all([
      fetch("/assets/vendor/ant-canvas.css").then((r) => (r.ok ? r.text() : "")).catch(() => ""),
      fetch("/assets/vendor/ant-canvas.runtime.iife.js").then((r) => (r.ok ? r.text() : "")).catch(() => ""),
      fetch("/assets/vendor/ant-canvas.bundle.js").then((r) => (r.ok ? r.text() : "")).catch(() => ""),
    ]).then(([cssText, runtimeJs, bundleJs]) => ({ cssText, runtimeJs, bundleJs }));
  }
  return cachedCanvasAssetsPromise;
}

const ARTIFACT_CSP =
  `<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' blob: data:; style-src 'unsafe-inline' data:; img-src data: blob:; font-src data:;">`;

function buildSandboxedArtifactHtml(rawHtml, bundleJs) {
  let html = String(rawHtml || "");
  // If the artifact references ant-canvas, inline the local bundle so it works inside a null-origin sandbox.
  if (bundleJs) {
    const inlineTag = `<script>${bundleJs.replace(/<\/script>/gi, "<\\/script>")}<\/script>`;
    html = html.replace(
      /<script\b[^>]*\bsrc=["'][^"']*ant-canvas(?:\.bundle|\.iife)?\.js["'][^>]*>\s*<\/script>/gi,
      inlineTag
    );
  }
  if (/<head\b[^>]*>/i.test(html)) {
    return html.replace(/<head\b[^>]*>/i, (m) => `${m}\n${ARTIFACT_CSP}`);
  }
  if (/<html\b[^>]*>/i.test(html)) {
    return html.replace(/<html\b[^>]*>/i, (m) => `${m}<head>${ARTIFACT_CSP}</head>`);
  }
  return `<!doctype html><html><head><meta charset="utf-8">${ARTIFACT_CSP}</head><body>${html}</body></html>`;
}

const LOCK_ICON_CLOSED = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="4" y="11" width="16" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/></svg>`;
const LOCK_ICON_OPEN = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="4" y="11" width="16" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 7.4-2"/></svg>`;
const EDIT_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 20h9"/><path d="M16.5 3.5a2.12 2.12 0 1 1 3 3L7 19l-4 1 1-4Z"/></svg>`;
const FOLDER_ICON = `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4 20h16a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.93a2 2 0 0 1-1.66-.9l-.82-1.2A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13c0 1.1.9 2 2 2Z"/></svg>`;
const AGENTS_ADD_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M15 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7Z"/><path d="M14 2v4a2 2 0 0 0 2 2h4"/><path d="M9 15h6"/><path d="M12 12v6"/></svg>`;
const OUTLINE_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="8" y1="6" x2="21" y2="6"/><line x1="8" y1="12" x2="21" y2="12"/><line x1="8" y1="18" x2="21" y2="18"/><line x1="3" y1="6" x2="3.01" y2="6"/><line x1="3" y1="12" x2="3.01" y2="12"/><line x1="3" y1="18" x2="3.01" y2="18"/></svg>`;
const EYE_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7-10-7-10-7Z"/><circle cx="12" cy="12" r="3"/></svg>`;
const EYE_OFF_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9.88 9.88a3 3 0 1 0 4.24 4.24"/><path d="M10.73 5.08A10.43 10.43 0 0 1 12 5c6.5 0 10 7 10 7a13.16 13.16 0 0 1-1.67 2.68"/><path d="M6.61 6.61A13.53 13.53 0 0 0 2 12s3.5 7 10 7a9.74 9.74 0 0 0 5.39-1.61"/><line x1="2" y1="2" x2="22" y2="22"/></svg>`;
const COPY_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>`;
const CHECK_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12"/></svg>`;
const UNDO_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 7v6h6"/><path d="M21 17a9 9 0 0 0-9-9 9 9 0 0 0-6 2.3L3 13"/></svg>`;
const X_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>`;
const CHEVRON_UP_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="18 15 12 9 6 15"/></svg>`;
const CHEVRON_DOWN_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="6 9 12 15 18 9"/></svg>`;
const ATTACH_ICON = `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 11.5l-8.5 8.5a5 5 0 0 1-7.07-7.07l9.2-9.2a3.3 3.3 0 1 1 4.67 4.67l-9.2 9.2a1.65 1.65 0 0 1-2.34-2.34L16 7"/></svg>`;
const PLUS_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>`;

function splitLines(text) {
  if (!text) return [];
  const norm = String(text).replace(/\r\n/g, "\n");
  const lines = norm.split("\n");
  if (norm.endsWith("\n") && lines[lines.length - 1] === "") {
    lines.pop();
  }
  return lines;
}

/**
 * Extracts optional YAML frontmatter (`--- ... ---` at top of file, up to 60 lines)
 * and returns { properties, bodyText, bodyStartLine } with exact 1-based line numbers.
 */
export function parseFrontMatter(text) {
  const lines = splitLines(text);
  if (lines.length < 3 || lines[0].trim() !== "---") {
    return { properties: [], bodyText: text || "", bodyStartLine: 1 };
  }
  let end = -1;
  const maxScan = Math.min(lines.length, 61);
  for (let i = 1; i < maxScan; i++) {
    if (lines[i].trim() === "---") {
      end = i;
      break;
    }
  }
  if (end === -1) {
    return { properties: [], bodyText: text || "", bodyStartLine: 1 };
  }
  const properties = [];
  for (let i = 1; i < end; i++) {
    const raw = lines[i];
    if (!raw.trim()) continue;
    if ((raw.startsWith(" ") || raw.startsWith("\t") || raw.trimStart().startsWith("-")) && properties.length > 0) {
      const item = raw.trim().replace(/^-\s*/, "").replace(/^["']|["']$/g, "");
      if (item) {
        const prev = properties[properties.length - 1];
        prev.value = prev.value ? `${prev.value}, ${item}` : item;
      }
      continue;
    }
    const colon = raw.indexOf(":");
    if (colon === -1) continue;
    const key = raw.slice(0, colon).trim();
    let value = raw.slice(colon + 1).trim();
    if (value.startsWith("[") && value.endsWith("]")) {
      value = value.slice(1, -1).trim();
    }
    value = value.replace(/^["']|["']$/g, "");
    if (key) properties.push({ key, value });
  }
  if (!properties.length) {
    return { properties: [], bodyText: text || "", bodyStartLine: 1 };
  }
  return {
    properties,
    bodyText: lines.slice(end + 1).join("\n"),
    bodyStartLine: end + 2,
  };
}

/**
 * Compact LCS line diff over a trimmed middle slice.
 * Handles large files (2,000+ lines) instantaneously by stripping common prefix/suffix first.
 */
export function computeFullLineOps(beforeText, afterText) {
  const oldLines = splitLines(beforeText);
  const newLines = splitLines(afterText);

  let prefix = 0;
  const minLen = Math.min(oldLines.length, newLines.length);
  while (prefix < minLen && oldLines[prefix] === newLines[prefix]) prefix++;

  let suffix = 0;
  while (
    suffix < minLen - prefix &&
    oldLines[oldLines.length - 1 - suffix] === newLines[newLines.length - 1 - suffix]
  ) {
    suffix++;
  }

  const oldMid = oldLines.slice(prefix, oldLines.length - suffix);
  const newMid = newLines.slice(prefix, newLines.length - suffix);

  const ops = [];
  for (let i = 0; i < prefix; i++) {
    ops.push({ type: "equal", oldLine: i + 1, newLine: i + 1, text: oldLines[i] });
  }

  if (oldMid.length * newMid.length <= 250000) {
    const m = oldMid.length;
    const n = newMid.length;
    const dp = Array.from({ length: m + 1 }, () => new Int32Array(n + 1));
    for (let i = m - 1; i >= 0; i--) {
      for (let j = n - 1; j >= 0; j--) {
        if (oldMid[i] === newMid[j]) {
          dp[i][j] = dp[i + 1][j + 1] + 1;
        } else {
          dp[i][j] = dp[i + 1][j] >= dp[i][j + 1] ? dp[i + 1][j] : dp[i][j + 1];
        }
      }
    }
    let i = 0;
    let j = 0;
    while (i < m && j < n) {
      if (oldMid[i] === newMid[j]) {
        ops.push({ type: "equal", oldLine: prefix + i + 1, newLine: prefix + j + 1, text: oldMid[i] });
        i++;
        j++;
      } else if (dp[i + 1][j] >= dp[i][j + 1]) {
        ops.push({ type: "remove", oldLine: prefix + i + 1, newLine: null, text: oldMid[i] });
        i++;
      } else {
        ops.push({ type: "add", oldLine: null, newLine: prefix + j + 1, text: newMid[j] });
        j++;
      }
    }
    while (i < m) {
      ops.push({ type: "remove", oldLine: prefix + i + 1, newLine: null, text: oldMid[i] });
      i++;
    }
    while (j < n) {
      ops.push({ type: "add", oldLine: null, newLine: prefix + j + 1, text: newMid[j] });
      j++;
    }
  } else {
    for (let i = 0; i < oldMid.length; i++) {
      ops.push({ type: "remove", oldLine: prefix + i + 1, newLine: null, text: oldMid[i] });
    }
    for (let j = 0; j < newMid.length; j++) {
      ops.push({ type: "add", oldLine: null, newLine: prefix + j + 1, text: newMid[j] });
    }
  }

  const oldSuffixStart = oldLines.length - suffix;
  const newSuffixStart = newLines.length - suffix;
  for (let i = 0; i < suffix; i++) {
    ops.push({
      type: "equal",
      oldLine: oldSuffixStart + i + 1,
      newLine: newSuffixStart + i + 1,
      text: oldLines[oldSuffixStart + i],
    });
  }
  return ops;
}

/** Intraline word-level highlight for a paired removed/added line. */
function highlightIntralinePair(oldText, newText) {
  const tokenize = (s) => s.match(/[A-Za-z0-9_]+|\s+|[^\sA-Za-z0-9_]/g) || [];
  const a = tokenize(oldText);
  const b = tokenize(newText);
  if (a.length > 200 || b.length > 200) {
    return { oldHTML: escapeHTML(oldText), newHTML: escapeHTML(newText) };
  }
  let p = 0;
  const minL = Math.min(a.length, b.length);
  while (p < minL && a[p] === b[p]) p++;
  let s = 0;
  while (s < minL - p && a[a.length - 1 - s] === b[b.length - 1 - s]) s++;

  const oldPre = escapeHTML(a.slice(0, p).join(""));
  const oldMid = escapeHTML(a.slice(p, a.length - s).join(""));
  const oldSuf = escapeHTML(a.slice(a.length - s).join(""));

  const newPre = escapeHTML(b.slice(0, p).join(""));
  const newMid = escapeHTML(b.slice(p, b.length - s).join(""));
  const newSuf = escapeHTML(b.slice(b.length - s).join(""));

  return {
    oldHTML: oldPre + (oldMid ? `<mark class="ws-diff-word-del">${oldMid}</mark>` : "") + oldSuf,
    newHTML: newPre + (newMid ? `<mark class="ws-diff-word-add">${newMid}</mark>` : "") + newSuf,
  };
}

/**
 * Splits a Markdown body into logical blocks with exact 1-based file line numbers
 * (headings, fenced code blocks, lists, blockquotes, tables, paragraphs) plus any
 * reference-link definitions (`[id]: url`) so per-block rendering resolves all links.
 */
export function segmentMarkdownBlocks(text, startLineOffset = 1) {
  const lines = splitLines(text);
  const refLinks = new Map();
  const refLineSet = new Set();
  let scanFence = false;
  for (let idx = 0; idx < lines.length; idx++) {
    const trimmed = lines[idx].trim();
    if (/^(```|~~~)/.test(trimmed)) {
      scanFence = !scanFence;
      continue;
    }
    if (!scanFence) {
      const m = lines[idx].match(/^\s{0,3}\[([^\]]+)\]:\s*(\S+)(?:\s+.*)?$/);
      if (m) {
        refLinks.set(m[1].trim().toLowerCase(), m[2].trim().replace(/^<|>$/g, ""));
        refLineSet.add(idx);
      }
    }
  }

  const blocks = [];
  let i = 0;

  while (i < lines.length) {
    const raw = lines[i];
    const trimmed = raw.trim();
    if (!trimmed || refLineSet.has(i)) {
      i++;
      continue;
    }

    // Fenced code block
    if (/^(```|~~~)/.test(trimmed)) {
      const fence = trimmed.slice(0, 3);
      const start = i;
      i++;
      while (i < lines.length && !lines[i].trim().startsWith(fence)) i++;
      if (i < lines.length) i++;
      blocks.push({
        startLine: startLineOffset + start,
        endLine: startLineOffset + i - 1,
        raw: lines.slice(start, i).join("\n"),
        kind: "code",
      });
      continue;
    }

    // ATX heading (single line)
    if (/^#{1,6}\s+/.test(trimmed)) {
      blocks.push({
        startLine: startLineOffset + i,
        endLine: startLineOffset + i,
        raw,
        kind: "heading",
      });
      i++;
      continue;
    }

    // Horizontal rule
    if (/^(\*{3,}|-{3,}|_{3,})$/.test(trimmed)) {
      blocks.push({
        startLine: startLineOffset + i,
        endLine: startLineOffset + i,
        raw,
        kind: "hr",
      });
      i++;
      continue;
    }

    // Blockquote / Callout
    if (trimmed.startsWith(">")) {
      const start = i;
      while (i < lines.length && lines[i].trim().startsWith(">")) i++;
      blocks.push({
        startLine: startLineOffset + start,
        endLine: startLineOffset + i - 1,
        raw: lines.slice(start, i).join("\n"),
        kind: "quote",
      });
      continue;
    }

    // List block (unordered, ordered, or task list, keeping loose items together)
    if (/^(\s*)([-*+]|\d+[.)])\s+/.test(raw)) {
      const start = i;
      i++;
      while (i < lines.length) {
        const l = lines[i];
        const t = l.trim();
        if (!t) {
          let next = i + 1;
          while (next < lines.length && !lines[next].trim()) next++;
          if (next < lines.length && (/^(\s*)([-*+]|\d+[.)])\s+/.test(lines[next]) || /^\s{2,}/.test(lines[next]))) {
            i = next;
            continue;
          }
          break;
        }
        if (/^(\s*)([-*+]|\d+[.)])\s+/.test(l) || /^\s{2,}/.test(l)) {
          i++;
        } else {
          break;
        }
      }
      blocks.push({
        startLine: startLineOffset + start,
        endLine: startLineOffset + i - 1,
        raw: lines.slice(start, i).join("\n"),
        kind: "list",
      });
      continue;
    }

    // GFM table
    if (trimmed.includes("|") && i + 1 < lines.length && /^\s*\|?[\s:-]+\|/.test(lines[i + 1])) {
      const start = i;
      i += 2;
      while (i < lines.length && lines[i].trim().includes("|")) i++;
      blocks.push({
        startLine: startLineOffset + start,
        endLine: startLineOffset + i - 1,
        raw: lines.slice(start, i).join("\n"),
        kind: "table",
      });
      continue;
    }

    // Regular paragraph until blank line or next structural block
    const start = i;
    i++;
    while (i < lines.length) {
      if (refLineSet.has(i)) break;
      const t = lines[i].trim();
      if (!t || /^(```|~~~)/.test(t) || /^#{1,6}\s+/.test(t) || t.startsWith(">") || /^([-*+]|\d+[.)])\s+/.test(t)) {
        break;
      }
      i++;
    }
    blocks.push({
      startLine: startLineOffset + start,
      endLine: startLineOffset + i - 1,
      raw: lines.slice(start, i).join("\n"),
      kind: "paragraph",
    });
  }
  return { blocks, refLinks };
}

function findOverlappingLock(locks, startLine, endLine) {
  if (!Array.isArray(locks) || !locks.length) return null;
  return locks.find((l) => l.startLine <= endLine && l.endLine >= startLine) || null;
}

function isAgentsFilename(path) {
  return path === "AGENTS.md" || path === "agents.md";
}

function formatRelativeTime(value) {
  if (value === null || value === undefined || value === "") return "";
  let ts = NaN;
  if (typeof value === "number") {
    // Swift JSONEncoder encodes Date as seconds since 2001-01-01 if not ISO8601.
    ts = value > 1e12 ? value : (value > 1e9 ? value * 1000 : (value + 978307200) * 1000);
  } else {
    ts = Date.parse(String(value));
  }
  if (Number.isNaN(ts)) return "";
  const secs = Math.max(0, Math.round((Date.now() - ts) / 1000));
  if (secs < 15) return "just now";
  if (secs < 60) return `${secs}s ago`;
  const mins = Math.round(secs / 60);
  if (mins < 60) return `${mins}m ago`;
  const hrs = Math.round(mins / 60);
  if (hrs < 24) return `${hrs}h ago`;
  const d = new Date(ts);
  return d.toLocaleDateString(undefined, { month: "short", day: "numeric" });
}

async function copyPlainText(text) {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
      return true;
    }
  } catch {}
  try {
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "");
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    ta.style.top = "0";
    ta.style.left = "0";
    document.body.appendChild(ta);
    ta.focus();
    ta.select();
    ta.setSelectionRange(0, ta.value.length);
    const ok = document.execCommand("copy");
    ta.remove();
    return Boolean(ok);
  } catch {
    return false;
  }
}

function lineOffsetInText(text, lineNumber) {
  if (!text || lineNumber <= 1) return 0;
  const lines = String(text).split("\n");
  let pos = 0;
  const target = Math.min(lineNumber - 1, lines.length);
  for (let i = 0; i < target; i++) {
    pos += lines[i].length + 1;
  }
  return pos;
}

export function createWorkspacePane({ onFilesChanged, onToggleProtect, onAttachFile, isFileAttached } = {}) {
  const paneEl = document.getElementById("workspace-pane");
  const resizeEl = document.getElementById("ws-pane-resize");
  const closeBtn = document.getElementById("ws-pane-close");
  const browseFilesBtn = document.getElementById("ws-browse-files-btn");
  const fileSelect = document.getElementById("ws-file-select");
  const fileChevronEl = document.getElementById("ws-file-chevron");
  const attachFileBtn = document.getElementById("ws-attach-file-btn");
  const protectBtn = document.getElementById("ws-protect-btn");
  const agentsBtn = document.getElementById("ws-agents-btn");
  const headBarEl = document.getElementById("ws-pane-head-bar");
  const tabsEl = document.getElementById("ws-pane-tabs");
  const modesEl = document.getElementById("ws-pane-modes");
  const subbarEl = document.getElementById("ws-pane-subbar");
  const outlineWrapEl = document.getElementById("ws-outline-wrap");
  const outlineIconEl = document.getElementById("ws-outline-icon");
  const outlineChevronEl = document.getElementById("ws-outline-chevron");
  const outlineSelect = document.getElementById("ws-outline-select");
  const statsEl = document.getElementById("ws-pane-stats");
  const hunkNavEl = document.getElementById("ws-hunk-nav");
  const hunkLabelEl = document.getElementById("ws-hunk-label");
  const hunkPrevBtn = document.getElementById("ws-hunk-prev");
  const hunkNextBtn = document.getElementById("ws-hunk-next");
  const bannerEl = document.getElementById("ws-approval-banner");
  const bannerTitleEl = document.getElementById("ws-approval-title");
  const bannerSubEl = document.getElementById("ws-approval-sub");
  const approveOnceBtn = document.getElementById("ws-approve-once");
  const approveFileBtn = document.getElementById("ws-approve-file");
  const declineBtn = document.getElementById("ws-approve-decline");
  const undoBtn = document.getElementById("ws-undo-btn");
  const dismissBannerBtn = document.getElementById("ws-banner-dismiss");
  const bodyEl = document.getElementById("ws-pane-body");
  if (browseFilesBtn) browseFilesBtn.innerHTML = FOLDER_ICON;
  if (attachFileBtn) attachFileBtn.innerHTML = ATTACH_ICON;
  if (fileChevronEl) fileChevronEl.innerHTML = CHEVRON_DOWN_ICON;
  if (outlineIconEl) outlineIconEl.innerHTML = OUTLINE_ICON;
  if (outlineChevronEl) outlineChevronEl.innerHTML = CHEVRON_DOWN_ICON;
  if (hunkPrevBtn) hunkPrevBtn.innerHTML = CHEVRON_UP_ICON;
  if (hunkNextBtn) hunkNextBtn.innerHTML = CHEVRON_DOWN_ICON;
  if (undoBtn) undoBtn.innerHTML = `${UNDO_ICON}<span>Undo</span>`;
  if (dismissBannerBtn) dismissBannerBtn.innerHTML = `${CHECK_ICON}<span>Done</span>`;

  const internal = {
    open: false,
    files: [],
    workspaceMeta: { writable: false, hasAgentsFile: false, agentsPath: null, agentsWords: 0 },
    recent: new Map(), // path -> docState
    activePath: null,
    mode: "preview", // "diff" | "preview" | "file" | "edit" | "history" | "agents-setup" | "files"
    showDiffHighlights: true,
    fileFilter: "",
    expandedFolds: new Set(),
    hunkIndices: [],
    activeHunk: 0,
    pendingResolver: null, // { planId, path, resolve }
    openRequestSeq: 0,
    fileGrants: new Set(),
    widthPx: 0,
    lastClickedSourceLine: null,
    editorDraft: "",
    editorDirty: false,
    editorFocusLine: null,
    canConfigureProtect: false,
    protectedPaths: [],
    builtInProtected: [],
  };

  const SHIELD_ICON = `<svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3l7 3v6c0 4.5-3 7.5-7 9-4-1.5-7-4.5-7-9V6l7-3z"/></svg>`;

  function normalizeProtectedPath(raw) {
    let s = String(raw || "").trim().replace(/\\/g, "/");
    while (s.startsWith("./")) s = s.slice(2);
    while (s.startsWith("/")) s = s.slice(1);
    return s;
  }

  function normalizeProtectedPattern(raw) {
    let s = normalizeProtectedPath(raw);
    if (s.endsWith("/")) s = `${s}**`;
    return s;
  }

  // Memoized O(P * T) glob matcher matching Swift PermissionStore.globMatch (no regex, zero ReDoS).
  function globMatch(rawPattern, rawPath) {
    const pat = normalizeProtectedPattern(rawPattern).toLowerCase();
    const txt = normalizeProtectedPath(rawPath).toLowerCase();
    if (!pat || !txt) return false;
    const pLen = pat.length;
    const tLen = txt.length;
    const memo = new Int8Array((pLen + 1) * (tLen + 1)); // 0 = unknown, 1 = false, 2 = true

    function dp(pi, ti) {
      const idx = pi * (tLen + 1) + ti;
      if (memo[idx] !== 0) return memo[idx] === 2;
      let ok = false;
      if (pi === pLen) {
        ok = ti === tLen;
      } else if (pat[pi] === "*") {
        if (pi + 1 < pLen && pat[pi + 1] === "*") {
          let nextPi = pi + 2;
          if (nextPi < pLen && pat[nextPi] === "/") {
            // `**/` matches zero or more directory segments.
            if (dp(nextPi + 1, ti)) {
              ok = true;
            } else {
              for (let k = ti; k < tLen; k++) {
                if (txt[k] === "/" && dp(nextPi + 1, k + 1)) {
                  ok = true;
                  break;
                }
              }
            }
          } else {
            for (let k = ti; k <= tLen; k++) {
              if (dp(nextPi, k)) {
                ok = true;
                break;
              }
            }
          }
        } else {
          // Single `*` matches anything except `/`.
          for (let k = ti; k <= tLen; k++) {
            if (dp(pi + 1, k)) {
              ok = true;
              break;
            }
            if (k < tLen && txt[k] === "/") break;
          }
        }
      } else if (pat[pi] === "?") {
        ok = ti < tLen && txt[ti] !== "/" && dp(pi + 1, ti + 1);
      } else {
        ok = ti < tLen && pat[pi] === txt[ti] && dp(pi + 1, ti + 1);
      }
      memo[idx] = ok ? 2 : 1;
      return ok;
    }

    return dp(0, 0);
  }

  function matchProtectedPattern(path, pattern) {
    return globMatch(pattern, path);
  }

  function setProtectionState({ canConfigure = false, protectedPaths = [], builtInProtected = [] } = {}) {
    internal.canConfigureProtect = Boolean(canConfigure);
    internal.protectedPaths = Array.isArray(protectedPaths) ? protectedPaths.slice() : [];
    internal.builtInProtected = Array.isArray(builtInProtected) ? builtInProtected.slice() : [];
    renderProtectButton();
  }

  function resolveDocProtection(docPath) {
    const normDoc = normalizeProtectedPath(docPath).toLowerCase();
    const exactMatch = internal.protectedPaths.find((r) => normalizeProtectedPath(r).toLowerCase() === normDoc) || null;
    const globMatchRule = exactMatch || internal.protectedPaths.find((r) => matchProtectedPattern(docPath, r)) || null;
    const builtInMatch = internal.builtInProtected.find((r) => matchProtectedPattern(docPath, r)) || null;
    return { exactMatch, globMatch: globMatchRule, builtInMatch };
  }

  function renderProtectButton() {
    if (!protectBtn) return;
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc || internal.mode === "files" || internal.mode === "agents-setup") {
      protectBtn.hidden = true;
      return;
    }
    const { exactMatch, globMatch: globMatchRule, builtInMatch } = resolveDocProtection(doc.path);
    const isProtected = Boolean(globMatchRule || builtInMatch);
    if (!isProtected && !internal.canConfigureProtect) {
      protectBtn.hidden = true;
      return;
    }
    const onlyBuiltIn = Boolean(builtInMatch && !globMatchRule);
    protectBtn.hidden = false;
    protectBtn.classList.toggle("is-protected", isProtected);
    protectBtn.setAttribute("aria-pressed", String(isProtected));
    protectBtn.disabled = !internal.canConfigureProtect || onlyBuiltIn;
    protectBtn.innerHTML = `${SHIELD_ICON}<span>${isProtected ? "Protected" : "Protect"}</span>`;
    protectBtn.title = onlyBuiltIn
      ? `Protected by built-in rule "${builtInMatch}" (always asks before editing)`
      : isProtected
        ? (exactMatch ? "Protected file (always asks before editing). Click to remove." : `Protected by pattern "${globMatchRule}". Manage in Settings.`)
        : "Always ask before editing this file, even in Auto-edit mode";
  }

  function setOpen(flag) {
    internal.open = Boolean(flag);
    if (!paneEl) return;
    paneEl.hidden = !internal.open;
    document.body.classList.toggle("has-workspace-pane", internal.open);
    if (internal.open && internal.widthPx > 0) {
      document.body.style.setProperty("--ws-pane-width", `${internal.widthPx}px`);
    } else if (!internal.open) {
      document.body.style.removeProperty("--ws-pane-width");
    }
    const headerBtn = document.getElementById("files-pane-btn");
    if (headerBtn) headerBtn.setAttribute("aria-pressed", String(internal.open));
  }

  function setWorkspaceFiles(files) {
    internal.files = Array.isArray(files) ? files : [];
    renderFileSelector();
  }

  function setWorkspaceMeta(meta) {
    internal.workspaceMeta = {
      writable: Boolean(meta?.writable),
      hasAgentsFile: Boolean(meta?.hasAgentsFile),
      agentsPath: meta?.agentsPath || null,
      agentsWords: meta?.agentsWords || 0,
      gitBranch: meta?.gitBranch || null,
      gitDirtyCount: Number(meta?.gitDirtyCount) || 0,
      gitAhead: Number(meta?.gitAhead) || 0,
      gitBehind: Number(meta?.gitBehind) || 0,
    };
    renderAgentsButton();
    if (internal.mode === "files") {
      renderFilesBrowserView();
    }
  }

  function resetSession() {
    internal.openRequestSeq += 1;
    internal.fileGrants.clear();
    if (internal.pendingResolver) {
      const prev = internal.pendingResolver;
      internal.pendingResolver = null;
      prev.resolve("decline");
    }
    internal.recent.clear();
    internal.activePath = null;
    internal.expandedFolds.clear();
    internal.lastClickedSourceLine = null;
    internal.editorDraft = "";
    internal.editorDirty = false;
    setOpen(false);
  }

  function hasFileGrant(path) {
    return internal.fileGrants.has(path);
  }

  async function openFile(path, { preferredMode = null, focusLine = null } = {}) {
    if (!path) return;
    if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
    internal.editorDirty = false;
    // Never overwrite a file that has an active pending diff approval awaiting the user.
    if (internal.pendingResolver && internal.pendingResolver.path === path) {
      const pendingDoc = internal.recent.get(path);
      if (pendingDoc) {
        internal.openRequestSeq += 1;
        internal.activePath = path;
        internal.mode = preferredMode && preferredMode !== "edit" ? preferredMode : "diff";
        setOpen(true);
        render();
        return;
      }
    }
    const reqSeq = ++internal.openRequestSeq;
    setOpen(true);
    try {
      const resp = await fetch(`/v1/workspace/file?path=${encodeURIComponent(path)}`);
      if (reqSeq !== internal.openRequestSeq) return;
      if (!resp.ok) {
        const err = await resp.json().catch(() => ({}));
        showErrorBody(err?.error?.message || `Could not open ${path}`);
        return;
      }
      const data = await resp.json();
      if (reqSeq !== internal.openRequestSeq) return;
      if (internal.pendingResolver && internal.pendingResolver.path === data.path) return;
      const prev = internal.recent.get(data.path);
      const keepApplied = prev?.status === "applied" && prev.afterContent === data.content;
      const doc = {
        path: data.path,
        isMarkdown: Boolean(data.isMarkdown),
        content: data.content || "",
        beforeContent: keepApplied ? prev.beforeContent : null,
        afterContent: data.content || "",
        outline: data.outline || [],
        locks: data.locks || [],
        history: data.history || [],
        totalLines: data.totalLines || 0,
        wordCount: data.wordCount || 0,
        readingMinutes: data.readingMinutes || 0,
        status: keepApplied ? "applied" : "viewing",
        summary: keepApplied ? prev.summary : "",
        statsLabel: keepApplied ? prev.statsLabel : "",
        added: keepApplied ? prev.added : 0,
        removed: keepApplied ? prev.removed : 0,
        editId: keepApplied ? prev.editId : null,
        planId: null,
        forcePrompt: false,
        touchedLocks: [],
        warningLines: [],
      };
      internal.recent.set(doc.path, doc);
      internal.activePath = doc.path;
      internal.expandedFolds.clear();
      internal.lastClickedSourceLine = null;
      internal.editorDraft = doc.content;
      internal.editorDirty = false;
      internal.editorFocusLine = focusLine;
      if (preferredMode) {
        internal.mode = preferredMode;
      } else if (doc.status === "applied" && doc.beforeContent !== null) {
        internal.mode = "diff";
      } else {
        internal.mode = supportsPreview(doc) ? "preview" : "file";
      }
      render();
    } catch (e) {
      showErrorBody(e?.message || "Failed to load file.");
    }
  }

  function enterEditMode(focusLine = null) {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc || !internal.workspaceMeta.writable || doc.status === "pending") return;
    internal.editorDraft = doc.afterContent ?? doc.content ?? "";
    internal.editorDirty = false;
    internal.editorFocusLine = focusLine;
    internal.mode = "edit";
    render();
  }

  async function saveInlineEdit() {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc) return;
    const textarea = bodyEl?.querySelector("#ws-inline-editor");
    const content = textarea ? textarea.value : internal.editorDraft;
    const saveBtn = bodyEl?.querySelector("#ws-editor-save");
    if (saveBtn) {
      saveBtn.disabled = true;
      saveBtn.textContent = "Saving...";
    }
    try {
      const resp = await fetch("/v1/workspace/save", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ path: doc.path, content }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        const errEl = bodyEl?.querySelector("#ws-editor-status");
        if (errEl) errEl.textContent = data?.error?.message || "Could not save file.";
        if (saveBtn) {
          saveBtn.disabled = false;
          saveBtn.textContent = "Save";
        }
        return;
      }
      doc.content = data.content || "";
      doc.afterContent = data.content || "";
      doc.beforeContent = null;
      doc.outline = data.outline || [];
      doc.locks = data.locks || [];
      doc.history = data.history || doc.history || [];
      doc.totalLines = data.totalLines || 0;
      doc.wordCount = data.wordCount || 0;
      doc.readingMinutes = data.readingMinutes || 0;
      doc.status = "viewing";
      doc.added = 0;
      doc.removed = 0;
      internal.editorDraft = doc.content;
      internal.editorDirty = false;
      internal.mode = supportsPreview(doc) ? "preview" : "file";
      render();
      if (onFilesChanged) onFilesChanged();
    } catch (e) {
      const errEl = bodyEl?.querySelector("#ws-editor-status");
      if (errEl) errEl.textContent = e?.message || "Save failed.";
      if (saveBtn) {
        saveBtn.disabled = false;
        saveBtn.textContent = "Save";
      }
    }
  }

  async function createAgentsFromTemplate(template) {
    try {
      const resp = await fetch("/v1/workspace/agents/init", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ template }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        if (resp.status === 409) {
          await openFile("AGENTS.md", { preferredMode: "edit" });
          return;
        }
        showErrorBody(data?.error?.message || "Could not create AGENTS.md.");
        return;
      }
      const doc = {
        path: data.path || "AGENTS.md",
        isMarkdown: true,
        content: data.content || "",
        beforeContent: null,
        afterContent: data.content || "",
        outline: data.outline || [],
        locks: data.locks || [],
        history: data.history || [],
        totalLines: data.totalLines || 0,
        wordCount: data.wordCount || 0,
        readingMinutes: data.readingMinutes || 0,
        status: "viewing",
        summary: "",
        statsLabel: "",
        added: 0,
        removed: 0,
        editId: null,
        planId: null,
        forcePrompt: false,
        touchedLocks: [],
        warningLines: [],
      };
      internal.recent.set(doc.path, doc);
      internal.activePath = doc.path;
      internal.editorDraft = doc.content;
      internal.editorDirty = false;
      internal.editorFocusLine = 1;
      internal.mode = "edit";
      internal.workspaceMeta.hasAgentsFile = true;
      internal.workspaceMeta.agentsPath = doc.path;
      internal.workspaceMeta.agentsWords = doc.wordCount;
      render();
      if (onFilesChanged) onFilesChanged();
    } catch (e) {
      showErrorBody(e?.message || "Could not create AGENTS.md.");
    }
  }

  function openAgentsAction() {
    setOpen(true);
    if (internal.workspaceMeta.hasAgentsFile) {
      openFile(internal.workspaceMeta.agentsPath || "AGENTS.md");
    } else {
      internal.mode = "agents-setup";
      render();
    }
  }

  /**
   * Opens a staged edit/write plan in the split pane and returns a Promise resolving to:
   * "apply" | "allow-file" | "decline"
   */
  function reviewPlan(plan, signal) {
    internal.openRequestSeq += 1;
    const prev = internal.recent.get(plan.path);
    const doc = {
      path: plan.path,
      isMarkdown: Boolean(plan.isMarkdown),
      content: plan.afterContent || "",
      beforeContent: plan.beforeContent || "",
      afterContent: plan.afterContent || "",
      outline: plan.outline || [],
      locks: plan.locks || prev?.locks || [],
      history: prev?.history || [],
      totalLines: plan.totalLines || 0,
      wordCount: plan.wordCount || 0,
      readingMinutes: plan.readingMinutes || 0,
      status: "pending",
      kind: plan.kind || "edit",
      summary: plan.summary || `Edit ${plan.path}`,
      statsLabel: plan.statsLabel || "",
      added: plan.added || 0,
      removed: plan.removed || 0,
      planId: plan.planId,
      editId: null,
      matchedBy: plan.matchedBy || null,
      forcePrompt: Boolean(plan.forcePrompt),
      touchedLocks: plan.touchedLocks || [],
      warningLines: plan.warningLines || [],
    };
    internal.recent.set(doc.path, doc);
    internal.activePath = doc.path;
    internal.expandedFolds.clear();
    internal.showDiffHighlights = true;
    internal.mode = "diff";
    setOpen(true);
    render();
    scrollToFirstChange();

    return new Promise((resolve) => {
      if (signal?.aborted) {
        resolve("decline");
        return;
      }
      const onAbort = () => {
        if (internal.pendingResolver?.planId === plan.planId) {
          internal.pendingResolver = null;
          markDocStatus(plan.path, "declined");
          resolve("decline");
        }
      };
      signal?.addEventListener("abort", onAbort, { once: true });
      internal.pendingResolver = {
        planId: plan.planId,
        path: plan.path,
        resolve: (decision) => {
          signal?.removeEventListener("abort", onAbort);
          resolve(decision);
        },
      };
    });
  }

  function showAppliedPlan(plan, appliedResp) {
    const prev = internal.recent.get(appliedResp.path || plan.path);
    const content = appliedResp.content ?? plan.afterContent ?? "";
    const doc = {
      path: appliedResp.path || plan.path,
      isMarkdown: Boolean(plan.isMarkdown),
      content,
      beforeContent: plan.beforeContent || "",
      afterContent: content,
      outline: appliedResp.outline || plan.outline || [],
      locks: appliedResp.locks || prev?.locks || [],
      history: appliedResp.history || prev?.history || [],
      totalLines: splitLines(content).length,
      wordCount: appliedResp.wordCount ?? plan.wordCount ?? 0,
      readingMinutes: appliedResp.readingMinutes ?? plan.readingMinutes ?? 0,
      status: "applied",
      kind: plan.kind || "edit",
      summary: appliedResp.summary || plan.summary,
      statsLabel: plan.statsLabel || "",
      added: plan.added || 0,
      removed: plan.removed || 0,
      planId: null,
      editId: appliedResp.editId || null,
      forcePrompt: false,
      touchedLocks: [],
      warningLines: [],
    };
    internal.recent.set(doc.path, doc);
    internal.activePath = doc.path;
    internal.expandedFolds.clear();
    setOpen(true);
    render();
    scrollToFirstChange();
    if (onFilesChanged) onFilesChanged();
  }

  function markDocStatus(path, status) {
    const doc = internal.recent.get(path);
    if (!doc) return;
    doc.status = status;
    doc.planId = null;
    doc.forcePrompt = false;
    doc.touchedLocks = [];
    doc.warningLines = [];
    if (status === "declined") {
      doc.afterContent = doc.beforeContent;
      doc.content = doc.beforeContent;
    }
    render();
  }

  function focusPath(path, preferredMode = null) {
    const existing = internal.recent.get(path);
    if (existing) {
      internal.activePath = path;
      if (preferredMode) internal.mode = preferredMode;
      setOpen(true);
      render();
      scrollToFirstChange();
    } else {
      openFile(path, { preferredMode });
    }
  }

  function showErrorBody(message) {
    if (!bodyEl) return;
    bodyEl.innerHTML = `<div class="ws-pane-empty">${escapeHTML(message)}</div>`;
  }

  async function toggleLockRange(path, startLine, endLine, label = null) {
    const doc = internal.recent.get(path);
    if (!doc) return;
    const existing = findOverlappingLock(doc.locks, startLine, endLine);
    try {
      if (existing) {
        if (existing.source === "inline") return;
        const resp = await fetch("/v1/workspace/unlock", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ path, id: existing.id }),
        });
        if (resp.ok) {
          const data = await resp.json();
          doc.locks = data.locks || [];
          render();
          if (onFilesChanged) onFilesChanged();
        }
      } else {
        const resp = await fetch("/v1/workspace/locks", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ path, startLine, endLine, label }),
        });
        if (resp.ok) {
          const data = await resp.json();
          doc.locks = data.locks || [];
          render();
          if (onFilesChanged) onFilesChanged();
        }
      }
    } catch {
      // Locks remain authoritative on server.
    }
  }

  async function restoreSnapshot(editId, state = "before") {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc || doc.status === "pending" || internal.pendingResolver?.path === doc.path) return;
    try {
      const resp = await fetch("/v1/workspace/restore", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ editId, state }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        showErrorBody(data?.error?.message || "Could not restore snapshot.");
        return;
      }
      doc.status = "reverted";
      doc.summary = `Restored ${doc.path}`;
      doc.statsLabel = "Previous copy backed up automatically";
      doc.editId = data.safetyRecordId || null;
      doc.content = data.content || "";
      doc.afterContent = data.content || "";
      doc.beforeContent = null;
      doc.outline = data.outline || [];
      doc.locks = data.locks || doc.locks || [];
      doc.history = data.history || doc.history || [];
      doc.totalLines = splitLines(doc.content).length;
      doc.wordCount = data.wordCount || 0;
      doc.readingMinutes = data.readingMinutes || 0;
      doc.added = 0;
      doc.removed = 0;
      internal.mode = supportsPreview(doc) ? "preview" : "file";
      render();
      if (onFilesChanged) onFilesChanged();
    } catch (e) {
      showErrorBody(e?.message || "Restore failed.");
    }
  }

  function renderAgentsButton() {
    if (!agentsBtn) return;
    const { hasAgentsFile, writable, agentsWords } = internal.workspaceMeta;
    if (!hasAgentsFile && !writable) {
      agentsBtn.hidden = true;
      return;
    }
    agentsBtn.hidden = false;
    agentsBtn.classList.toggle("is-active", hasAgentsFile);
    if (hasAgentsFile) {
      agentsBtn.innerHTML = `<span class="ws-agents-dot"></span><span>AGENTS.md</span>`;
      agentsBtn.title = `Workspace instructions active (${agentsWords} words) · click to view or edit`;
    } else {
      agentsBtn.innerHTML = `${AGENTS_ADD_ICON}<span>AGENTS.md</span>`;
      agentsBtn.title = "Add workspace instructions (voice, style rules, and editing preferences)";
    }
  }

  function renderFileSelector() {
    if (!fileSelect) return;
    const textFiles = internal.files.filter((f) => f.kind === "text" || f.kind === "file");
    const opts = [`<option value="">Open file...</option>`];
    for (const f of textFiles) {
      const sel = f.path === internal.activePath ? " selected" : "";
      opts.push(`<option value="${escapeHTML(f.path)}"${sel}>${escapeHTML(f.path)}</option>`);
    }
    fileSelect.innerHTML = opts.join("");
  }

  function renderTabs() {
    if (!tabsEl) return;
    // The header file picker already switches files cleanly; only surface tabs when
    // multiple pending approvals are queued at once so nothing gets missed.
    const pendingEntries = [...internal.recent.values()].filter((d) => d.status === "pending");
    if (pendingEntries.length <= 1) {
      tabsEl.hidden = true;
      return;
    }
    tabsEl.hidden = false;
    tabsEl.innerHTML = pendingEntries.map((doc) => {
      const active = doc.path === internal.activePath && internal.mode !== "agents-setup" ? " is-active" : "";
      const name = doc.path.split("/").pop() || doc.path;
      const badge = doc.status === "pending"
        ? `<span class="ws-tab-dot is-pending" title="Pending approval"></span>`
        : "";
      const lockBadge = (doc.locks?.length || 0) > 0
        ? `<span class="ws-tab-lock" title="${doc.locks.length} locked">${LOCK_ICON_CLOSED}</span>`
        : "";
      return (
        `<button class="ws-pane-tab${active}" type="button" data-ws-tab="${escapeHTML(doc.path)}" title="${escapeHTML(doc.path)}">` +
          badge +
          `<span>${escapeHTML(name)}</span>` +
          lockBadge +
        `</button>`
      );
    }).join("");
  }

  function renderModes(doc) {
    if (!modesEl) return;
    if (internal.mode === "agents-setup" || internal.mode === "files" || !doc) {
      modesEl.innerHTML = "";
      return;
    }
    const hasDiff = (doc.status === "pending" || doc.status === "applied") && doc.beforeContent !== null;
    const modes = [];
    if (hasDiff) modes.push({ id: "diff", label: "Diff" });
    if (supportsPreview(doc)) modes.push({ id: "preview", label: "Preview" });
    modes.push({ id: "file", label: supportsPreview(doc) ? "Source" : "File" });
    if (internal.workspaceMeta.writable && doc.status !== "pending") {
      modes.push({ id: "edit", label: internal.editorDirty ? "Edit *" : "Edit" });
    }
    const histCount = doc.history?.length || 0;
    modes.push({
      id: "history",
      label: "History",
      count: histCount,
      title: histCount > 0 ? `History (${histCount} saved snapshots)` : "History",
    });

    if (!modes.some((m) => m.id === internal.mode)) {
      internal.mode = modes[0]?.id || "file";
    }

    modesEl.innerHTML = modes.map((m) => {
      const countBadge = m.count > 0 ? `<span class="ws-mode-count">${m.count}</span>` : "";
      const titleAttr = m.title ? ` title="${escapeHTML(m.title)}"` : "";
      const active = m.id === internal.mode;
      return (
        `<button class="ws-mode-btn" type="button" role="tab" data-ws-mode="${m.id}" aria-pressed="${active}" aria-selected="${active}"${titleAttr}>` +
          `<span>${m.label}</span>` +
          countBadge +
        `</button>`
      );
    }).join("");
  }

  function buildOutlineOptions(items) {
    const opts = [`<option value="">Sections (${items.length})</option>`];
    for (const item of items) {
      const wc = item.wordCount ? ` · ${item.wordCount}w` : "";
      opts.push(`<option value="${item.line}">L${item.line} · ${escapeHTML(item.title)}${wc}</option>`);
    }
    return opts.join("");
  }

  function syncSubbarVisibility() {
    if (!subbarEl) return;
    const showOutline = outlineWrapEl ? !outlineWrapEl.hidden : false;
    const showHunk = hunkNavEl ? !hunkNavEl.hidden : false;
    subbarEl.hidden = !(showOutline || showHunk);
  }

  function renderOutline(doc) {
    if (!outlineSelect || !outlineWrapEl) return;
    const items = doc?.outline || [];
    // Preview mode embeds the compact Sections picker inside the document bar to avoid extra chrome rows.
    const hideInSubbar = !items.length
      || internal.mode === "preview"
      || internal.mode === "history"
      || internal.mode === "edit"
      || internal.mode === "agents-setup"
      || internal.mode === "files";
    if (hideInSubbar) {
      outlineWrapEl.hidden = true;
      syncSubbarVisibility();
      return;
    }
    outlineWrapEl.hidden = false;
    outlineSelect.innerHTML = buildOutlineOptions(items);
    syncSubbarVisibility();
  }

  function renderBanner(doc) {
    if (!bannerEl) return;
    if (!doc || internal.mode === "agents-setup" || internal.mode === "files" || (doc.status !== "pending" && doc.status !== "applied" && doc.status !== "reverted")) {
      bannerEl.hidden = true;
      return;
    }
    bannerEl.hidden = false;
    bannerEl.classList.remove("is-pending", "is-applied", "is-reverted", "is-locked-warning");
    if (doc.status === "pending") {
      bannerEl.classList.add("is-pending");
      if (dismissBannerBtn) dismissBannerBtn.hidden = true;
      if (doc.forcePrompt && doc.touchedLocks?.length) {
        bannerEl.classList.add("is-locked-warning");
        const firstLock = doc.touchedLocks[0];
        const range = firstLock.startLine === firstLock.endLine
          ? `line ${firstLock.startLine}`
          : `lines ${firstLock.startLine}-${firstLock.endLine}`;
        bannerTitleEl.textContent = `Locked lines affected (${range})`;
        bannerSubEl.textContent = doc.warningLines?.[0] || "This edit changes text you locked. Confirm to override, or keep locked.";
        approveOnceBtn.hidden = false;
        approveOnceBtn.innerHTML = `${LOCK_ICON_OPEN}<span>Override lock and apply</span>`;
        approveFileBtn.hidden = true;
        declineBtn.hidden = false;
        declineBtn.innerHTML = `${LOCK_ICON_CLOSED}<span>Keep locked</span>`;
        undoBtn.hidden = true;
      } else if (doc.forcePrompt) {
        bannerEl.classList.add("is-locked-warning");
        bannerTitleEl.textContent = `Protected file: ${doc.path}`;
        bannerSubEl.textContent = doc.warningLines?.[0] || "This file is on your protected warn list. Confirm to apply once, or decline.";
        approveOnceBtn.hidden = false;
        approveOnceBtn.innerHTML = `${CHECK_ICON}<span>Apply once</span>`;
        approveFileBtn.hidden = true;
        declineBtn.hidden = false;
        declineBtn.innerHTML = `<span>Decline</span>`;
        undoBtn.hidden = true;
      } else {
        bannerTitleEl.textContent = doc.summary || `Edit ${doc.path}`;
        bannerSubEl.textContent = doc.matchedBy === "trimmed"
          ? "Whitespace-normalized match · auto-backup saved"
          : "Auto-backup saved before writing";
        approveOnceBtn.hidden = false;
        approveOnceBtn.innerHTML = `${CHECK_ICON}<span>Apply</span>`;
        approveFileBtn.hidden = false;
        approveFileBtn.innerHTML = `<span>Allow ${escapeHTML(doc.path.split("/").pop())}</span>`;
        declineBtn.hidden = false;
        declineBtn.innerHTML = `<span>Decline</span>`;
        undoBtn.hidden = true;
      }
    } else if (doc.status === "applied") {
      bannerEl.classList.add("is-applied");
      bannerTitleEl.textContent = `Applied · ${doc.path}`;
      bannerSubEl.textContent = `${doc.statsLabel || "Saved"} · backup stored in History`;
      approveOnceBtn.hidden = true;
      approveFileBtn.hidden = true;
      declineBtn.hidden = true;
      undoBtn.hidden = !doc.editId;
      if (dismissBannerBtn) dismissBannerBtn.hidden = false;
    } else if (doc.status === "reverted") {
      bannerEl.classList.add("is-reverted");
      bannerTitleEl.textContent = doc.summary || `Restored · ${doc.path}`;
      bannerSubEl.textContent = doc.statsLabel || "Previous file contents restored";
      approveOnceBtn.hidden = true;
      approveFileBtn.hidden = true;
      declineBtn.hidden = true;
      undoBtn.hidden = true;
      if (dismissBannerBtn) dismissBannerBtn.hidden = false;
    }
  }

  function renderDiffView(doc) {
    const ops = computeFullLineOps(doc.beforeContent || "", doc.afterContent || "");
    const changedIdxs = [];
    for (let i = 0; i < ops.length; i++) {
      if (ops[i].type !== "equal") changedIdxs.push(i);
    }

    if (!changedIdxs.length) {
      if (hunkNavEl) hunkNavEl.hidden = true;
      syncSubbarVisibility();
      bodyEl.innerHTML = `<div class="ws-pane-empty">No line differences.</div>`;
      return;
    }

    const ctx = 3;
    const hunks = [];
    for (const idx of changedIdxs) {
      const lo = Math.max(0, idx - ctx);
      const hi = Math.min(ops.length - 1, idx + ctx);
      if (hunks.length && lo <= hunks[hunks.length - 1][1] + 1) {
        hunks[hunks.length - 1][1] = Math.max(hunks[hunks.length - 1][1], hi);
      } else {
        hunks.push([lo, hi]);
      }
    }

    internal.hunkIndices = hunks.map((_, i) => i);
    if (internal.activeHunk >= hunks.length) internal.activeHunk = 0;
    if (hunkNavEl) {
      hunkNavEl.hidden = hunks.length <= 1;
      if (hunkLabelEl) hunkLabelEl.textContent = `Change ${internal.activeHunk + 1} / ${hunks.length}`;
    }
    syncSubbarVisibility();

    const rows = [];
    let cursor = 0;
    for (let h = 0; h < hunks.length; h++) {
      const [lo, hi] = hunks[h];
      if (lo > cursor) {
        const foldKey = `${cursor}:${lo}`;
        if (internal.expandedFolds.has(foldKey)) {
          appendOpsRows(rows, ops, cursor, lo - 1, null, doc.locks);
        } else {
          const hiddenCount = lo - cursor;
          rows.push(
            `<button class="ws-diff-fold" type="button" data-ws-fold="${foldKey}">` +
              `⋯ Show ${hiddenCount} unchanged ${hiddenCount === 1 ? "line" : "lines"}` +
            `</button>`
          );
        }
      }
      appendOpsRows(rows, ops, lo, hi, h, doc.locks);
      cursor = hi + 1;
    }
    if (cursor < ops.length) {
      const foldKey = `${cursor}:${ops.length}`;
      if (internal.expandedFolds.has(foldKey)) {
        appendOpsRows(rows, ops, cursor, ops.length - 1, null, doc.locks);
      } else {
        const hiddenCount = ops.length - cursor;
        rows.push(
          `<button class="ws-diff-fold" type="button" data-ws-fold="${foldKey}">` +
            `⋯ Show ${hiddenCount} unchanged ${hiddenCount === 1 ? "line" : "lines"}` +
          `</button>`
        );
      }
    }

    bodyEl.innerHTML = `<div class="ws-diff-table" role="region" aria-label="Unified diff">${rows.join("")}</div>`;
  }

  function appendOpsRows(rows, ops, from, to, hunkIndex, locks) {
    let i = from;
    let markedHunk = false;
    while (i <= to) {
      const op = ops[i];
      if (op.type === "remove") {
        let rEnd = i;
        while (rEnd + 1 <= to && ops[rEnd + 1].type === "remove") rEnd++;
        let aStart = rEnd + 1;
        let aEnd = aStart - 1;
        while (aEnd + 1 <= to && ops[aEnd + 1].type === "add") aEnd++;

        const rCount = rEnd - i + 1;
        const aCount = aEnd - aStart + 1;
        const pairCount = Math.min(rCount, aCount);
        const delHTMLs = [];
        const addHTMLs = [];
        for (let k = 0; k < pairCount; k++) {
          const pair = highlightIntralinePair(ops[i + k].text, ops[aStart + k].text);
          delHTMLs.push(pair.oldHTML);
          addHTMLs.push(pair.newHTML);
        }
        for (let k = 0; k < rCount; k++) {
          const cur = ops[i + k];
          const hunkAttr = !markedHunk && hunkIndex !== null ? ` data-ws-hunk="${hunkIndex}"` : "";
          if (hunkAttr) markedHunk = true;
          const locked = Boolean(cur.oldLine && findOverlappingLock(locks, cur.oldLine, cur.oldLine));
          const html = k < pairCount ? delHTMLs[k] : escapeHTML(cur.text);
          rows.push(diffRowHTML("del", cur.oldLine, "", "-", html, hunkAttr, locked));
        }
        for (let k = 0; k < aCount; k++) {
          const cur = ops[aStart + k];
          const hunkAttr = !markedHunk && hunkIndex !== null ? ` data-ws-hunk="${hunkIndex}"` : "";
          if (hunkAttr) markedHunk = true;
          const html = k < pairCount ? addHTMLs[k] : escapeHTML(cur.text);
          rows.push(diffRowHTML("add", "", cur.newLine, "+", html, hunkAttr, false));
        }
        i = aCount > 0 ? aEnd + 1 : rEnd + 1;
        continue;
      }

      if (op.type === "add") {
        const hunkAttr = !markedHunk && hunkIndex !== null ? ` data-ws-hunk="${hunkIndex}"` : "";
        if (hunkAttr) markedHunk = true;
        rows.push(diffRowHTML("add", "", op.newLine, "+", escapeHTML(op.text), hunkAttr, false));
      } else {
        const locked = Boolean(op.oldLine && findOverlappingLock(locks, op.oldLine, op.oldLine));
        rows.push(diffRowHTML("ctx", op.oldLine, op.newLine, " ", escapeHTML(op.text), "", locked));
      }
      i++;
    }
  }

  function diffRowHTML(kind, oldNum, newNum, sign, contentHTML, extraAttr, isLocked) {
    const lineAttr = newNum ? ` data-ws-line="${newNum}"` : (oldNum ? ` data-ws-line="${oldNum}"` : "");
    const lockCls = isLocked ? " is-locked-line" : "";
    return (
      `<div class="ws-diff-row is-${kind}${lockCls}"${extraAttr}${lineAttr}>` +
        `<span class="ws-diff-ln">${oldNum}</span>` +
        `<span class="ws-diff-ln">${newNum}</span>` +
        `<span class="ws-diff-sign">${sign}</span>` +
        `<span class="ws-diff-code">${contentHTML || " "}</span>` +
      `</div>`
    );
  }

  function renderFileView(doc) {
    if (hunkNavEl) hunkNavEl.hidden = true;
    const lines = splitLines(doc.afterContent ?? doc.content ?? "");
    const hasChanges = doc.beforeContent !== null && doc.beforeContent !== doc.afterContent;
    const changedSet = new Set();
    if (hasChanges && internal.showDiffHighlights) {
      const ops = computeFullLineOps(doc.beforeContent, doc.afterContent);
      for (const op of ops) {
        if (op.type === "add" && op.newLine) changedSet.add(op.newLine);
      }
    }
    const toggleBtn = hasChanges
      ? `<button class="ws-doc-action" type="button" data-ws-toggle-highlights>${internal.showDiffHighlights ? `${EYE_OFF_ICON}<span>Hide changes</span>` : `${EYE_ICON}<span>Show changes</span>`}</button>`
      : "";
    const lockHint = doc.status === "pending"
      ? (toggleBtn ? `<div class="ws-lock-tip ws-lock-tip--row"><span>Pending review</span>${toggleBtn}</div>` : "")
      : `<div class="ws-lock-tip ws-lock-tip--row"><span>Click a line number to lock it, or Shift-click a second line to lock a range.</span>${toggleBtn}</div>`;

    let firstChangedMarked = false;
    const html = lines.map((line, idx) => {
      const num = idx + 1;
      const isChanged = changedSet.has(num);
      const lockObj = findOverlappingLock(doc.locks, num, num);
      const cls = [
        "ws-code-row",
        isChanged ? "is-changed" : "",
        lockObj ? "is-locked-line" : "",
      ].filter(Boolean).join(" ");
      const firstAttr = isChanged && !firstChangedMarked ? ` data-ws-first-change="true"` : "";
      if (firstAttr) firstChangedMarked = true;
      const title = lockObj
        ? `Locked (${lockObj.startLine === lockObj.endLine ? `L${lockObj.startLine}` : `L${lockObj.startLine}-L${lockObj.endLine}`}). Click to unlock.`
        : "Click to lock line (Shift-click to lock a range)";
      return (
        `<div class="${cls}" data-ws-line="${num}"${firstAttr}>` +
          `<button class="ws-file-ln" type="button" data-ws-lock-line="${num}" title="${escapeHTML(title)}">` +
            (lockObj ? `<span class="ws-ln-lock">${LOCK_ICON_CLOSED}</span>` : "") +
            `<span>${num}</span>` +
          `</button>` +
          `<span class="ws-file-code">${escapeHTML(line) || " "}</span>` +
        `</div>`
      );
    }).join("");
    bodyEl.innerHTML = lockHint + `<div class="ws-file-view">${html || `<div class="ws-pane-empty">(empty file)</div>`}</div>`;
  }

  function renderMarkdownPreview(doc) {
    if (hunkNavEl) hunkNavEl.hidden = true;
    syncSubbarVisibility();
    const afterText = doc.afterContent ?? doc.content ?? "";
    const parsedFM = parseFrontMatter(afterText);
    const { blocks, refLinks } = segmentMarkdownBlocks(parsedFM.bodyText, parsedFM.bodyStartLine);

    const hasDiff = doc.beforeContent !== null && doc.beforeContent !== afterText;
    const beforeSet = new Set();
    if (hasDiff && internal.showDiffHighlights && doc.beforeContent) {
      const beforeFM = parseFrontMatter(doc.beforeContent);
      for (const b of segmentMarkdownBlocks(beforeFM.bodyText, beforeFM.bodyStartLine).blocks) {
        beforeSet.add(b.raw.trim());
      }
    }
    const showChanged = hasDiff && internal.showDiffHighlights;
    const canEdit = internal.workspaceMeta.writable && doc.status !== "pending";
    const isAgents = isAgentsFilename(doc.path);

    const metaParts = [];
    if (doc.wordCount > 0) metaParts.push(`${doc.wordCount.toLocaleString()} words`);
    if (doc.readingMinutes > 0) metaParts.push(`${doc.readingMinutes} min read`);
    const lockCount = doc.locks?.length || 0;
    if (lockCount > 0) metaParts.push(`${lockCount} locked`);

    const outlineItems = doc.outline || [];
    const inlineOutlineHTML = outlineItems.length
      ? `<div class="ws-outline-wrap is-inline">` +
          `<span class="ws-outline-icon">${OUTLINE_ICON}</span>` +
          `<select class="ws-outline-select" data-ws-outline-jump aria-label="Jump to section">${buildOutlineOptions(outlineItems)}</select>` +
          `<span class="ws-outline-chevron">${CHEVRON_DOWN_ICON}</span>` +
        `</div>`
      : "";

    const docHeaderHTML =
      `<div class="ws-doc-header">` +
        `<div class="ws-doc-header-left">` +
          inlineOutlineHTML +
          `<div class="ws-doc-meta">${escapeHTML(metaParts.join(" · ") || `${doc.totalLines} lines`)}</div>` +
        `</div>` +
        `<div class="ws-doc-header-actions">` +
          (hasDiff
            ? `<button class="ws-doc-action" type="button" data-ws-toggle-highlights title="Toggle change highlights in preview">${internal.showDiffHighlights ? `${EYE_OFF_ICON}<span>Hide changes</span>` : `${EYE_ICON}<span>Show changes</span>`}</button>`
            : "") +
          `<button class="ws-doc-action" type="button" data-ws-export-html title="Export standalone offline HTML report"><span>Export HTML</span></button>` +
          `<button class="ws-doc-action" type="button" data-ws-copy-doc title="Copy Markdown">${COPY_ICON}<span>Copy</span></button>` +
        `</div>` +
      `</div>`;

    const agentsNoticeHTML = isAgents
      ? `<div class="ws-agents-active-banner">` +
          `<span class="ws-agents-dot"></span>` +
          `<span>Loaded automatically into every chat turn for this workspace.</span>` +
        `</div>`
      : "";

    const frontMatterHTML = parsedFM.properties.length
      ? `<dl class="ws-frontmatter">` +
          parsedFM.properties.map((p) => (
            `<div class="ws-fm-row">` +
              `<dt class="ws-fm-key">${escapeHTML(p.key)}</dt>` +
              `<dd class="ws-fm-val">${escapeHTML(p.value)}</dd>` +
            `</div>`
          )).join("") +
        `</dl>`
      : "";

    let firstMarked = false;
    const renderedBlocks = blocks.map((block) => {
      const isChanged = showChanged && !beforeSet.has(block.raw.trim());
      const lockObj = findOverlappingLock(doc.locks, block.startLine, block.endLine);
      const isInlineLock = lockObj?.source === "inline";
      const cls = [
        "ws-md-block",
        `is-${block.kind}`,
        isChanged ? "ws-md-changed" : "",
        lockObj ? "is-locked" : "",
      ].filter(Boolean).join(" ");
      const firstAttr = isChanged && !firstMarked ? ` data-ws-first-change="true"` : "";
      if (firstAttr) firstMarked = true;
      const rangeLabel = block.startLine === block.endLine
        ? `L${block.startLine}`
        : `L${block.startLine}-L${block.endLine}`;
      const lockTitle = lockObj
        ? (isInlineLock ? `Inline lock (${rangeLabel})` : `Locked (${rangeLabel}). Click to unlock.`)
        : `Lock this ${block.kind} (${rangeLabel}) so the assistant checks before editing it`;
      const blockHTML = renderMarkdown(block.raw, refLinks);
      return (
        `<div class="${cls}" data-ws-line="${block.startLine}" data-ws-end="${block.endLine}"${firstAttr}>` +
          `<div class="ws-block-rail">` +
            `<button class="ws-block-lock-btn${lockObj ? " is-active" : ""}" type="button" ` +
              `data-ws-block-lock="${block.startLine}:${block.endLine}" ` +
              `title="${escapeHTML(lockTitle)}" aria-label="${escapeHTML(lockTitle)}" aria-pressed="${String(Boolean(lockObj))}" ${isInlineLock ? "disabled" : ""}>` +
              (lockObj ? LOCK_ICON_CLOSED : LOCK_ICON_OPEN) +
            `</button>` +
            (canEdit
              ? `<button class="ws-block-edit-btn" type="button" data-ws-edit-doc="${block.startLine}" title="Edit at line ${block.startLine}" aria-label="Edit at line ${block.startLine}">${EDIT_ICON}</button>`
              : "") +
          `</div>` +
          `<div class="ws-md-block-inner">` +
            blockHTML +
          `</div>` +
          (lockObj ? `<span class="ws-block-lock-tag" aria-hidden="true">${LOCK_ICON_CLOSED} ${rangeLabel}${isInlineLock ? " inline" : ""}</span>` : "") +
        `</div>`
      );
    }).join("");

    const emptyNotice = !blocks.length && !parsedFM.properties.length
      ? `<p class="ws-pane-empty">(empty Markdown file)</p>`
      : "";

    bodyEl.innerHTML =
      `<div class="ws-doc-sheet">` +
        docHeaderHTML +
        agentsNoticeHTML +
        `<article class="ws-md-preview md">${frontMatterHTML}${renderedBlocks}${emptyNotice}</article>` +
      `</div>`;
    hydrateAll(bodyEl);
  }

  function renderHtmlArtifactPreview(doc) {
    if (hunkNavEl) hunkNavEl.hidden = true;
    syncSubbarVisibility();
    const rawHtml = doc.afterContent ?? doc.content ?? "";
    const fileName = String(doc.path || "artifact.html").split("/").pop();
    bodyEl.innerHTML =
      `<div class="ws-html-preview-shell">` +
        `<div class="ws-html-bar">` +
          `<div class="ws-html-bar-left">` +
            `<strong class="ws-html-name">${escapeHTML(fileName)}</strong>` +
            `<span class="ws-html-badge" title="Runs in an isolated null-origin iframe with network blocked">Sandboxed</span>` +
          `</div>` +
          `<div class="ws-html-bar-actions">` +
            `<button class="ws-doc-action" type="button" data-ws-html-reload title="Reload preview"><span>Reload</span></button>` +
            `<button class="ws-doc-action" type="button" data-ws-html-download title="Download standalone HTML"><span>Download</span></button>` +
          `</div>` +
        `</div>` +
        `<iframe class="ws-html-iframe" sandbox="allow-scripts allow-downloads allow-modals" referrerpolicy="no-referrer" title="${escapeHTML(fileName)}"></iframe>` +
      `</div>`;
    const frame = bodyEl.querySelector(".ws-html-iframe");
    loadCanvasAssets().then(({ bundleJs }) => {
      if (frame && frame.isConnected) {
        frame.srcdoc = buildSandboxedArtifactHtml(rawHtml, bundleJs);
      }
    });
  }

  function renderEditView(doc) {
    if (hunkNavEl) hunkNavEl.hidden = true;
    const isAgents = isAgentsFilename(doc.path);
    const subtitle = isAgents
      ? "Changes take effect on the next chat turn · backup saved on disk"
      : "Cmd+S to save · automatic backup saved in History";
    bodyEl.innerHTML =
      `<div class="ws-editor-shell">` +
        `<div class="ws-editor-bar">` +
          `<div class="ws-editor-info">` +
            `<strong class="ws-editor-path">${escapeHTML(doc.path)}</strong>` +
            `<span class="ws-editor-status" id="ws-editor-status">${escapeHTML(subtitle)}</span>` +
          `</div>` +
          `<div class="ws-editor-actions">` +
            `<button class="app-btn app-btn--outline" type="button" id="ws-editor-cancel">${X_ICON}<span>Cancel</span></button>` +
            `<button class="app-btn ws-btn-apply" type="button" id="ws-editor-save">${CHECK_ICON}<span>Save</span></button>` +
          `</div>` +
        `</div>` +
        `<textarea class="ws-inline-editor" id="ws-inline-editor" spellcheck="${doc.isMarkdown ? "true" : "false"}">${escapeHTML(internal.editorDraft)}</textarea>` +
      `</div>`;

    const textarea = bodyEl.querySelector("#ws-inline-editor");
    const saveBtn = bodyEl.querySelector("#ws-editor-save");
    const cancelBtn = bodyEl.querySelector("#ws-editor-cancel");

    textarea?.addEventListener("input", () => {
      internal.editorDraft = textarea.value;
      if (!internal.editorDirty) {
        internal.editorDirty = true;
        renderModes(doc);
      }
    });
    textarea?.addEventListener("keydown", (e) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "s") {
        e.preventDefault();
        e.stopPropagation();
        saveInlineEdit();
      } else if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
        internal.editorDirty = false;
        internal.mode = supportsPreview(doc) ? "preview" : "file";
        render();
      }
    });
    saveBtn?.addEventListener("click", () => saveInlineEdit());
    cancelBtn?.addEventListener("click", () => {
      if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
      internal.editorDirty = false;
      internal.mode = supportsPreview(doc) ? "preview" : "file";
      render();
    });

    if (textarea) {
      requestAnimationFrame(() => {
        textarea.focus();
        if (internal.editorFocusLine && internal.editorFocusLine > 1) {
          const pos = lineOffsetInText(textarea.value, internal.editorFocusLine);
          textarea.setSelectionRange(pos, pos);
          const ratio = Math.min(1, internal.editorFocusLine / Math.max(1, splitLines(textarea.value).length));
          textarea.scrollTop = Math.max(0, textarea.scrollHeight * ratio - textarea.clientHeight * 0.35);
          internal.editorFocusLine = null;
        }
      });
    }
  }

  function renderFilesBrowserView() {
    if (hunkNavEl) hunkNavEl.hidden = true;
    const formatSize = (b) => (b < 1024 ? `${b} B` : `${Math.max(1, Math.round(b / 1024))} KB`);
    const fuzzyMatch = (path, query) => {
      const p = path.toLowerCase();
      if (p.includes(query)) return true;
      let qi = 0;
      for (let i = 0; i < p.length && qi < query.length; i++) {
        if (p[i] === query[qi]) qi++;
      }
      return qi === query.length;
    };
    const renderBrowserItems = () => {
      const q = internal.fileFilter.trim().toLowerCase();
      const onlyChanged = Boolean(internal.onlyChangedFiles);
      const list = internal.files.filter((f) => {
        if (onlyChanged && !f.gitStatus) return false;
        return !q || fuzzyMatch(f.path, q);
      });
      return list.length
        ? list.map((f) => {
            const active = f.path === internal.activePath ? " is-active" : "";
            const gitTag = f.gitStatus
              ? `<span class="ws-git-badge ws-git-badge--${f.gitStatus === "A" ? "add" : (f.gitStatus === "?" ? "untracked" : "mod")}" title="Git status: ${escapeHTML(f.gitStatus)}">${escapeHTML(f.gitStatus)}</span>`
              : "";
            const attached = Boolean(isFileAttached && isFileAttached(f.path));
            const kindTag = (f.kind === "image" || f.kind === "audio" || f.kind === "video")
              ? `<span class="ws-git-badge">${escapeHTML(f.kind)}</span>`
              : "";
            const openAttr = (f.kind === "text" || f.kind === "file")
              ? `data-ws-open-file="${escapeHTML(f.path)}"`
              : `data-ws-attach-file="${escapeHTML(f.path)}"`;
            const attachBtn = onAttachFile
              ? `<button class="ws-browser-attach${attached ? " is-attached" : ""}" type="button" data-ws-attach-file="${escapeHTML(f.path)}" title="${attached ? "Remove from chat message" : "Attach to chat message"}" aria-label="${attached ? "Remove" : "Attach"} ${escapeHTML(f.path)}">${attached ? CHECK_ICON : PLUS_ICON}</button>`
              : "";
            return (
              `<div class="ws-browser-row">` +
                `<button class="ws-browser-item${active}" type="button" ${openAttr}>` +
                  `<span class="ws-browser-name">${escapeHTML(f.path)}</span>` +
                  `<span class="ws-browser-right">${kindTag}${gitTag}<span class="ws-browser-meta">${escapeHTML(formatSize(f.bytes || 0))}</span></span>` +
                `</button>` +
                attachBtn +
              `</div>`
            );
          }).join("")
        : `<div class="ws-pane-empty">${onlyChanged ? "No uncommitted changes." : (q ? "No matching files." : "No files in this folder yet.")}</div>`;
    };

    const meta = internal.workspaceMeta || {};
    const changedCount = internal.files.filter((f) => f.gitStatus).length;
    const gitBar = meta.gitBranch
      ? `<div class="ws-browser-gitbar">` +
          `<span class="ws-git-branch" title="Git branch">${escapeHTML(meta.gitBranch)}${meta.gitAhead ? ` ↑${meta.gitAhead}` : ""}${meta.gitBehind ? ` ↓${meta.gitBehind}` : ""}</span>` +
          (changedCount > 0
            ? `<button class="ws-git-filter-btn${internal.onlyChangedFiles ? " is-active" : ""}" id="ws-git-changed-toggle" type="button" aria-pressed="${Boolean(internal.onlyChangedFiles)}">Changed (${changedCount})</button>`
            : `<span class="ws-git-clean">Clean</span>`) +
        `</div>`
      : "";

    const newFileBar = meta.writable
      ? `<form class="ws-newfile-form" id="ws-newfile-form">` +
          `<input class="app-input ws-newfile-input" id="ws-newfile-input" type="text" placeholder="New file (e.g. draft.md)" aria-label="New file name">` +
          `<button class="app-btn ws-btn-apply" type="submit">New file</button>` +
        `</form>` +
        `<div class="ws-newfile-err" id="ws-newfile-err" hidden></div>`
      : "";

    bodyEl.innerHTML =
      `<div class="ws-browser-view">` +
        `<div class="ws-browser-top">` +
          gitBar +
          `<input class="app-input ws-browser-search" id="ws-browser-search" type="search" placeholder="Fuzzy filter files..." value="${escapeHTML(internal.fileFilter)}" aria-label="Filter files">` +
          newFileBar +
        `</div>` +
        `<div class="ws-browser-list" id="ws-browser-list">${renderBrowserItems()}</div>` +
      `</div>`;

    const searchInput = bodyEl.querySelector("#ws-browser-search");
    const listEl = bodyEl.querySelector("#ws-browser-list");
    const changedToggle = bodyEl.querySelector("#ws-git-changed-toggle");
    changedToggle?.addEventListener("click", () => {
      internal.onlyChangedFiles = !internal.onlyChangedFiles;
      changedToggle.classList.toggle("is-active", internal.onlyChangedFiles);
      changedToggle.setAttribute("aria-pressed", String(internal.onlyChangedFiles));
      if (listEl) listEl.innerHTML = renderBrowserItems();
    });
    searchInput?.addEventListener("input", () => {
      internal.fileFilter = searchInput.value;
      if (listEl) listEl.innerHTML = renderBrowserItems();
    });

    const newForm = bodyEl.querySelector("#ws-newfile-form");
    const errEl = bodyEl.querySelector("#ws-newfile-err");
    newForm?.addEventListener("submit", async (e) => {
      e.preventDefault();
      if (errEl) { errEl.hidden = true; errEl.textContent = ""; }
      const inp = bodyEl.querySelector("#ws-newfile-input");
      let name = (inp?.value || "").trim();
      if (!name) return;
      if (!name.includes(".")) name += ".md";
      const exists = internal.files.some((f) => f.path.toLowerCase() === name.toLowerCase());
      if (exists) {
        if (errEl) {
          errEl.textContent = `"${name}" already exists. Click it below to open it.`;
          errEl.hidden = false;
        }
        return;
      }
      const isMd = /\.(md|markdown)$/i.test(name);
      const starter = isMd ? `# ${name.replace(/\.(md|markdown)$/i, "").replace(/[-_]+/g, " ")}\n\n` : "";
      try {
        const resp = await fetch("/v1/workspace/save", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ path: name, content: starter }),
        });
        if (!resp.ok) {
          const data = await resp.json().catch(() => ({}));
          if (errEl) {
            errEl.textContent = data?.error?.message || `Could not create "${name}".`;
            errEl.hidden = false;
          }
          return;
        }
        if (onFilesChanged) await onFilesChanged();
        await openFile(name, { preferredMode: "edit", focusLine: isMd ? 3 : 1 });
      } catch (err) {
        if (errEl) {
          errEl.textContent = err?.message || `Could not create "${name}".`;
          errEl.hidden = false;
        }
      }
    });
  }

  function renderAgentsSetupView() {
    if (hunkNavEl) hunkNavEl.hidden = true;
    bodyEl.innerHTML =
      `<div class="ws-agents-setup">` +
        `<div class="ws-agents-setup-head">` +
          `<h2>Add workspace instructions</h2>` +
          `<p>Create an <code>AGENTS.md</code> file at the root of your working folder. Every chat turn reads it automatically so the assistant matches your voice, structure, and rules.</p>` +
        `</div>` +
        `<div class="ws-agents-templates">` +
          `<button class="ws-agents-card" type="button" data-ws-agents-tpl="writing">` +
            `<div class="ws-agents-card-top"><strong>Writing and voice</strong><span class="ws-agents-badge">Recommended</span></div>` +
            `<p>Tone, prose rules, words to avoid, targeted draft editing habits, and locked-line discipline.</p>` +
          `</button>` +
          `<button class="ws-agents-card" type="button" data-ws-agents-tpl="notes">` +
            `<div class="ws-agents-card-top"><strong>Notes and research</strong></div>` +
            `<p>Preserves YAML frontmatter, scannable headings, and clean separation between facts and rough ideas.</p>` +
          `</button>` +
          `<button class="ws-agents-card" type="button" data-ws-agents-tpl="code">` +
            `<div class="ws-agents-card-top"><strong>Code project</strong></div>` +
            `<p>Outline-first navigation, minimal targeted diffs, API stability, and build or test commands.</p>` +
          `</button>` +
        `</div>` +
      `</div>`;
  }

  function renderHistoryView(doc) {
    if (hunkNavEl) hunkNavEl.hidden = true;
    const items = doc.history || [];
    if (!items.length) {
      bodyEl.innerHTML =
        `<div class="ws-history-view">` +
          `<div class="ws-pane-empty">No saved snapshots for this file yet. Every edit automatically saves a backup on disk before writing.</div>` +
        `</div>`;
      return;
    }

    const cards = items.map((snap) => {
      const when = formatRelativeTime(snap.timestampISO || snap.timestamp);
      const stats = [];
      if (snap.addedLines) stats.push(`<span class="ws-stat-add">+${snap.addedLines}</span>`);
      if (snap.removedLines) stats.push(`<span class="ws-stat-del">-${snap.removedLines}</span>`);
      const statsHTML = stats.length ? stats.join(" ") : `<span class="ws-stat-lines">snapshot</span>`;
      const label = snap.toolName === "restore"
        ? "Safety backup before restore"
        : snap.toolName === "manual_edit"
          ? `Direct edit · ${snap.summary}`
          : (snap.summary || snap.toolName);
      return (
        `<div class="ws-history-item">` +
          `<div class="ws-history-meta">` +
            `<div class="ws-history-title">${escapeHTML(label)}</div>` +
            `<div class="ws-history-sub">` +
              `${statsHTML}` +
              (when ? `<span class="ws-history-dot">·</span><span>${escapeHTML(when)}</span>` : "") +
              `<span class="ws-history-dot">·</span>` +
              `<code>${escapeHTML(snap.id)}</code>` +
            `</div>` +
          `</div>` +
          `<div class="ws-history-actions">` +
            (snap.existedBefore
              ? `<button class="app-btn app-btn--outline ws-restore-btn" type="button" data-ws-restore="${escapeHTML(snap.id)}" data-ws-state="before" title="Restore the file to how it looked right before this edit"${doc.status === "pending" ? " disabled" : ""}>Restore before</button>`
              : "") +
            `<button class="app-btn app-btn--outline ws-restore-btn" type="button" data-ws-restore="${escapeHTML(snap.id)}" data-ws-state="after" title="Restore the file to the version saved by this edit"${doc.status === "pending" ? " disabled" : ""}>Restore version</button>` +
          `</div>` +
        `</div>`
      );
    }).join("");

    bodyEl.innerHTML =
      `<div class="ws-history-view">` +
        `<div class="ws-lock-tip">Snapshots persist on disk across sessions. Restoring saves a backup of your current copy first.</div>` +
        `<div class="ws-history-list">${cards}</div>` +
      `</div>`;
  }

  function renderAttachButton() {
    if (!attachFileBtn) return;
    const show = Boolean(
      onAttachFile &&
      internal.activePath &&
      internal.mode !== "files" &&
      internal.mode !== "agents-setup"
    );
    attachFileBtn.hidden = !show;
    if (!show) return;
    const attached = Boolean(isFileAttached && isFileAttached(internal.activePath));
    attachFileBtn.classList.toggle("is-attached", attached);
    attachFileBtn.setAttribute("aria-pressed", String(attached));
    attachFileBtn.innerHTML = attached ? CHECK_ICON : ATTACH_ICON;
    attachFileBtn.title = attached ? "Remove from chat message" : "Attach this file to chat";
  }

  function render() {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    renderFileSelector();
    renderAttachButton();
    renderProtectButton();
    renderAgentsButton();
    renderTabs();
    renderModes(doc);
    renderOutline(doc);
    renderBanner(doc);

    if (statsEl) {
      if (doc && internal.mode !== "agents-setup" && internal.mode !== "files") {
        const parts = [];
        const hasDiff = doc.added > 0 || doc.removed > 0;
        if (hasDiff) {
          if (doc.added) parts.push(`<span class="ws-stat-add">+${doc.added}</span>`);
          if (doc.removed) parts.push(`<span class="ws-stat-del">-${doc.removed}</span>`);
        } else if (internal.mode !== "preview") {
          if (doc.isMarkdown && doc.wordCount > 0) {
            parts.push(`<span class="ws-stat-lines">${doc.wordCount.toLocaleString()}w · ${doc.readingMinutes}m</span>`);
          } else if (doc.totalLines > 0) {
            parts.push(`<span class="ws-stat-lines">${doc.totalLines} lines</span>`);
          }
          const lockCount = doc.locks?.length || 0;
          if (lockCount > 0) {
            parts.push(`<span class="ws-stat-locks" title="${lockCount} protected range${lockCount === 1 ? "" : "s"}">${LOCK_ICON_CLOSED} ${lockCount}</span>`);
          }
        }
        statsEl.hidden = parts.length === 0;
        statsEl.innerHTML = parts.join(" ");
      } else {
        statsEl.hidden = true;
      }
    }

    if (headBarEl) {
      const hasModes = Boolean(modesEl && modesEl.childElementCount > 0);
      const hasStats = Boolean(statsEl && !statsEl.hidden);
      headBarEl.hidden = !(hasModes || hasStats);
    }

    if (browseFilesBtn) {
      browseFilesBtn.setAttribute("aria-pressed", String(internal.mode === "files"));
    }

    if (internal.mode === "files") {
      renderFilesBrowserView();
      return;
    }

    if (internal.mode === "agents-setup") {
      renderAgentsSetupView();
      return;
    }

    if (!doc) {
      if (hunkNavEl) hunkNavEl.hidden = true;
      bodyEl.innerHTML = `<div class="ws-pane-empty">Select a document from your working folder, or ask the assistant to read or edit one.</div>`;
      return;
    }

    if (internal.mode === "edit") {
      renderEditView(doc);
    } else if (internal.mode === "history") {
      renderHistoryView(doc);
    } else if (internal.mode === "diff" && doc.beforeContent !== null) {
      renderDiffView(doc);
    } else if (internal.mode === "preview" && doc.isMarkdown) {
      renderMarkdownPreview(doc);
    } else if (internal.mode === "preview" && isHtmlFilename(doc.path)) {
      renderHtmlArtifactPreview(doc);
    } else {
      renderFileView(doc);
    }
  }

  function scrollToFirstChange() {
    requestAnimationFrame(() => {
      if (!bodyEl) return;
      const target =
        bodyEl.querySelector('[data-ws-hunk="0"]') ||
        bodyEl.querySelector('[data-ws-first-change="true"]');
      if (target) {
        target.scrollIntoView({ behavior: "smooth", block: "center" });
      }
    });
  }

  function jumpToHunk(delta) {
    if (!internal.hunkIndices.length) return;
    internal.activeHunk = (internal.activeHunk + delta + internal.hunkIndices.length) % internal.hunkIndices.length;
    if (hunkLabelEl) {
      hunkLabelEl.textContent = `Change ${internal.activeHunk + 1} / ${internal.hunkIndices.length}`;
    }
    const target = bodyEl?.querySelector(`[data-ws-hunk="${internal.activeHunk}"]`);
    if (target) target.scrollIntoView({ behavior: "smooth", block: "center" });
  }

  function jumpToLine(lineNumber) {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc) return;
    if (internal.mode === "diff" || internal.mode === "history" || internal.mode === "edit") {
      internal.mode = supportsPreview(doc) ? "preview" : "file";
      render();
    }
    requestAnimationFrame(() => {
      if (!bodyEl) return;
      const exact = bodyEl.querySelector(`[data-ws-line="${lineNumber}"]`);
      if (exact) {
        exact.scrollIntoView({ behavior: "smooth", block: "center" });
        exact.classList.add("is-flash");
        setTimeout(() => exact.classList.remove("is-flash"), 900);
      }
    });
  }

  function resolvePending(decision) {
    const pending = internal.pendingResolver;
    if (!pending) return;
    internal.pendingResolver = null;
    if (decision === "allow-file") {
      internal.fileGrants.add(pending.path);
    }
    pending.resolve(decision);
  }

  function resolvePendingPlan(planId, decision) {
    if (!internal.pendingResolver || internal.pendingResolver.planId !== planId) return false;
    resolvePending(decision);
    return true;
  }

  async function handleUndo() {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc || !doc.editId) return;
    undoBtn.disabled = true;
    try {
      const resp = await fetch("/v1/workspace/revert", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ editId: doc.editId }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        bannerSubEl.textContent = data?.error?.message || "Could not undo edit.";
        return;
      }
      doc.status = "reverted";
      doc.summary = `Reverted · ${doc.path}`;
      doc.statsLabel = "Previous file contents restored";
      doc.editId = null;
      doc.content = data.content || "";
      doc.afterContent = data.content || "";
      doc.beforeContent = null;
      doc.outline = data.outline || [];
      doc.locks = data.locks || doc.locks || [];
      doc.history = data.history || doc.history || [];
      doc.totalLines = splitLines(doc.content).length;
      doc.wordCount = data.wordCount || 0;
      doc.readingMinutes = data.readingMinutes || 0;
      doc.added = 0;
      doc.removed = 0;
      internal.mode = supportsPreview(doc) ? "preview" : "file";
      render();
      if (onFilesChanged) onFilesChanged();
    } catch (e) {
      bannerSubEl.textContent = e?.message || "Undo failed.";
    } finally {
      undoBtn.disabled = false;
    }
  }

  // Event wiring
  closeBtn?.addEventListener("click", () => setOpen(false));
  browseFilesBtn?.addEventListener("click", () => {
    if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
    internal.editorDirty = false;
    setOpen(true);
    if (internal.mode === "files" && internal.activePath) {
      const doc = internal.recent.get(internal.activePath);
      internal.mode = doc?.isMarkdown ? "preview" : "file";
    } else {
      internal.mode = "files";
    }
    render();
  });
  agentsBtn?.addEventListener("click", () => {
    if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
    internal.editorDirty = false;
    openAgentsAction();
  });
  attachFileBtn?.addEventListener("click", () => {
    if (!internal.activePath || !onAttachFile) return;
    Promise.resolve(onAttachFile(internal.activePath)).then(() => render());
  });
  protectBtn?.addEventListener("click", () => {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc || !internal.canConfigureProtect || !onToggleProtect) return;
    const { exactMatch, globMatch, builtInMatch } = resolveDocProtection(doc.path);
    if (builtInMatch && !globMatch) return;
    onToggleProtect(doc.path, { exactMatch, globMatch, builtInMatch });
  });
  dismissBannerBtn?.addEventListener("click", () => {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc) return;
    doc.status = "viewing";
    doc.beforeContent = null;
    doc.added = 0;
    doc.removed = 0;
    if (internal.mode === "diff") {
      internal.mode = supportsPreview(doc) ? "preview" : "file";
    }
    render();
  });
  fileSelect?.addEventListener("change", (e) => {
    const path = e.target.value;
    if (path) openFile(path);
  });
  tabsEl?.addEventListener("click", (e) => {
    const btn = e.target.closest("[data-ws-tab]");
    if (!btn) return;
    if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
    internal.editorDirty = false;
    internal.openRequestSeq += 1;
    internal.activePath = btn.getAttribute("data-ws-tab");
    internal.expandedFolds.clear();
    internal.lastClickedSourceLine = null;
    if (internal.mode === "agents-setup" || internal.mode === "edit") {
      const doc = internal.recent.get(internal.activePath);
      internal.mode = doc?.isMarkdown ? "preview" : "file";
    }
    render();
  });
  modesEl?.addEventListener("click", (e) => {
    const btn = e.target.closest("[data-ws-mode]");
    if (!btn) return;
    const next = btn.getAttribute("data-ws-mode");
    if (next === "edit") {
      enterEditMode();
    } else {
      if (internal.mode === "edit" && internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
      internal.editorDirty = false;
      internal.mode = next;
      render();
    }
  });
  outlineSelect?.addEventListener("change", (e) => {
    const line = parseInt(e.target.value, 10);
    if (line > 0) jumpToLine(line);
    e.target.value = "";
  });
  bodyEl?.addEventListener("change", (e) => {
    const sel = e.target.closest("[data-ws-outline-jump]");
    if (!sel) return;
    const line = parseInt(sel.value, 10);
    if (line > 0) jumpToLine(line);
    sel.value = "";
  });
  hunkPrevBtn?.addEventListener("click", () => jumpToHunk(-1));
  hunkNextBtn?.addEventListener("click", () => jumpToHunk(1));

  bodyEl?.addEventListener("click", (e) => {
    const toggleHighlightsBtn = e.target.closest("[data-ws-toggle-highlights]");
    if (toggleHighlightsBtn) {
      internal.showDiffHighlights = !internal.showDiffHighlights;
      render();
      return;
    }

    const attachBtn = e.target.closest("[data-ws-attach-file]");
    if (attachBtn && onAttachFile) {
      e.stopPropagation();
      const targetPath = attachBtn.getAttribute("data-ws-attach-file");
      if (targetPath) {
        Promise.resolve(onAttachFile(targetPath)).then(() => {
          if (internal.mode === "files") renderFilesBrowserView();
          else render();
        });
      }
      return;
    }

    const openFileBtn = e.target.closest("[data-ws-open-file]");
    if (openFileBtn) {
      const targetPath = openFileBtn.getAttribute("data-ws-open-file");
      if (targetPath) openFile(targetPath);
      return;
    }

    const foldBtn = e.target.closest("[data-ws-fold]");
    if (foldBtn) {
      internal.expandedFolds.add(foldBtn.getAttribute("data-ws-fold"));
      render();
      return;
    }

    const agentsTplBtn = e.target.closest("[data-ws-agents-tpl]");
    if (agentsTplBtn) {
      agentsTplBtn.disabled = true;
      createAgentsFromTemplate(agentsTplBtn.getAttribute("data-ws-agents-tpl"));
      return;
    }

    const copyDocBtn = e.target.closest("[data-ws-copy-doc]");
    if (copyDocBtn && internal.activePath) {
      const doc = internal.recent.get(internal.activePath);
      if (doc) {
        copyPlainText(doc.afterContent ?? doc.content ?? "").then((ok) => {
          if (!ok) return;
          copyDocBtn.innerHTML = `${CHECK_ICON}<span>Copied</span>`;
          setTimeout(() => { copyDocBtn.innerHTML = `${COPY_ICON}<span>Copy</span>`; }, 1400);
        });
      }
      return;
    }

    const copyCodeBtn = e.target.closest("[data-copy-code]");
    if (copyCodeBtn) {
      const code = copyCodeBtn.closest(".md-code")?.querySelector("pre code")?.textContent || "";
      if (code) {
        copyPlainText(code).then((ok) => {
          if (!ok) return;
          const span = copyCodeBtn.querySelector("span");
          if (span) {
            span.textContent = "Copied";
            setTimeout(() => { span.textContent = "Copy"; }, 1400);
          }
        });
      }
      return;
    }

    const exportHtmlBtn = e.target.closest("[data-ws-export-html]");
    if (exportHtmlBtn && internal.activePath) {
      const doc = internal.docs.get(internal.activePath);
      if (doc) {
        const md = doc.afterContent ?? doc.content ?? "";
        const stem = String(doc.path || "report").split("/").pop().replace(/\.[^.]+$/, "") || "report";
        const isDark = document.documentElement.dataset.theme === "dark";
        loadCanvasAssets().then(({ cssText, runtimeJs }) => {
          const html = compileDocument(md, {
            cssText,
            runtimeJs,
            theme: { preset: isDark ? "dark" : "paper" },
          });
          const blob = new Blob([html], { type: "text/html;charset=utf-8" });
          const url = URL.createObjectURL(blob);
          const a = document.createElement("a");
          a.href = url;
          a.download = `${stem}.html`;
          document.body.appendChild(a);
          a.click();
          a.remove();
          setTimeout(() => URL.revokeObjectURL(url), 1000);
        });
      }
      return;
    }

    const reloadHtmlBtn = e.target.closest("[data-ws-html-reload]");
    if (reloadHtmlBtn && internal.activePath) {
      const doc = internal.docs.get(internal.activePath);
      if (doc) renderHtmlArtifactPreview(doc);
      return;
    }

    const dlHtmlBtn = e.target.closest("[data-ws-html-download]");
    if (dlHtmlBtn && internal.activePath) {
      const doc = internal.docs.get(internal.activePath);
      if (doc) {
        const rawHtml = doc.afterContent ?? doc.content ?? "";
        const fileName = String(doc.path || "artifact.html").split("/").pop() || "artifact.html";
        loadCanvasAssets().then(({ bundleJs }) => {
          const standalone = buildSandboxedArtifactHtml(rawHtml, bundleJs);
          const blob = new Blob([standalone], { type: "text/html;charset=utf-8" });
          const url = URL.createObjectURL(blob);
          const a = document.createElement("a");
          a.href = url;
          a.download = fileName;
          document.body.appendChild(a);
          a.click();
          a.remove();
          setTimeout(() => URL.revokeObjectURL(url), 1000);
        });
      }
      return;
    }

    const editDocBtn = e.target.closest("[data-ws-edit-doc]");
    if (editDocBtn) {
      const line = parseInt(editDocBtn.getAttribute("data-ws-edit-doc"), 10) || 1;
      enterEditMode(line);
      return;
    }

    const blockLockBtn = e.target.closest("[data-ws-block-lock]");
    if (blockLockBtn && internal.activePath) {
      const [s, en] = blockLockBtn.getAttribute("data-ws-block-lock").split(":").map((n) => parseInt(n, 10));
      if (s > 0 && en >= s) {
        toggleLockRange(internal.activePath, s, en);
      }
      return;
    }

    const lineLockBtn = e.target.closest("[data-ws-lock-line]");
    if (lineLockBtn && internal.activePath) {
      const lineNum = parseInt(lineLockBtn.getAttribute("data-ws-lock-line"), 10);
      if (lineNum > 0) {
        if (e.shiftKey && internal.lastClickedSourceLine && internal.lastClickedSourceLine !== lineNum) {
          const lo = Math.min(internal.lastClickedSourceLine, lineNum);
          const hi = Math.max(internal.lastClickedSourceLine, lineNum);
          internal.lastClickedSourceLine = null;
          toggleLockRange(internal.activePath, lo, hi);
        } else {
          internal.lastClickedSourceLine = lineNum;
          toggleLockRange(internal.activePath, lineNum, lineNum);
        }
      }
      return;
    }

    const restoreBtn = e.target.closest("[data-ws-restore]");
    if (restoreBtn) {
      const editId = restoreBtn.getAttribute("data-ws-restore");
      const state = restoreBtn.getAttribute("data-ws-state") || "before";
      restoreBtn.disabled = true;
      restoreSnapshot(editId, state);
    }
  });

  // Double-click any paragraph/heading in Markdown Preview to jump into inline Edit at that line.
  bodyEl?.addEventListener("dblclick", (e) => {
    if (internal.mode !== "preview" || !internal.workspaceMeta.writable) return;
    if (e.target.closest("button, a, .md-code")) return;
    const block = e.target.closest(".ws-md-block");
    if (block) {
      const line = parseInt(block.getAttribute("data-ws-line"), 10) || 1;
      enterEditMode(line);
    }
  });

  approveOnceBtn?.addEventListener("click", () => resolvePending("apply"));
  approveFileBtn?.addEventListener("click", () => resolvePending("allow-file"));
  declineBtn?.addEventListener("click", () => resolvePending("decline"));
  undoBtn?.addEventListener("click", handleUndo);

  // Drag-to-resize split pane handle
  if (resizeEl) {
    resizeEl.addEventListener("pointerdown", (e) => {
      e.preventDefault();
      resizeEl.setPointerCapture(e.pointerId);
      document.body.classList.add("is-resizing-ws-pane");
      const onMove = (ev) => {
        const w = Math.max(360, Math.min(window.innerWidth * 0.68, window.innerWidth - ev.clientX - 12));
        internal.widthPx = Math.round(w);
        document.body.style.setProperty("--ws-pane-width", `min(${internal.widthPx}px, 68vw)`);
      };
      const onUp = () => {
        document.body.classList.remove("is-resizing-ws-pane");
        resizeEl.removeEventListener("pointermove", onMove);
        resizeEl.removeEventListener("pointerup", onUp);
        resizeEl.removeEventListener("pointercancel", onUp);
      };
      resizeEl.addEventListener("pointermove", onMove);
      resizeEl.addEventListener("pointerup", onUp);
      resizeEl.addEventListener("pointercancel", onUp);
    });
  }

  return {
    isOpen: () => internal.open,
    setOpen,
    openBrowser: () => {
      setOpen(true);
      internal.mode = "files";
      render();
    },
    openAgents: () => {
      openAgentsAction();
    },
    close: () => setOpen(false),
    toggle: () => {
      if (internal.open) setOpen(false);
      else {
        setOpen(true);
        if (!internal.activePath && internal.files.length) {
          const firstMd = internal.files.find((f) => /\.(md|markdown)$/i.test(f.path));
          const firstText = firstMd || internal.files.find((f) => f.kind === "text");
          if (firstText) openFile(firstText.path);
        } else if (!internal.activePath) {
          internal.mode = "files";
          render();
        } else {
          render();
        }
      }
    },
    setWorkspaceFiles,
    setWorkspaceMeta,
    setProtectionState,
    refreshAttachments: () => {
      renderAttachButton();
      if (internal.open && internal.mode === "files") {
        renderFilesBrowserView();
      }
    },
    resetSession,
    hasFileGrant,
    openFile,
    focusPath,
    reviewPlan,
    resolvePendingPlan,
    showAppliedPlan,
    markDocStatus,
  };
}
