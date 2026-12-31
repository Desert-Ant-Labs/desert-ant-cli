/* ============================================================================
 * Pure document, diff, Markdown segmentation, lock, and glob helpers
 * for the Web Chat Files inspector.
 * ============================================================================ */

import { escapeHTML } from "./markdown.js";

export function isHtmlFilename(path) {
  return /\.html?$/i.test(String(path || "").trim());
}

export function supportsPreview(doc) {
  return Boolean(doc && (doc.isMarkdown || isHtmlFilename(doc.path)));
}

let cachedCanvasAssetsPromise = null;
export function loadCanvasAssets() {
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
  `<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' blob: data:; style-src 'unsafe-inline' data:; img-src data: blob:; font-src data:; form-action 'none'; base-uri 'none'; worker-src 'none';">`;

export function buildSandboxedArtifactHtml(rawHtml, bundleJs) {
  let html = String(rawHtml || "").replace(/^\s*<!doctype\b[^>]*>/i, "").trim();
  // If the artifact references ant-canvas, inline the local bundle so it works inside a null-origin sandbox.
  if (bundleJs) {
    const inlineTag = `<script>${bundleJs.replace(/<\/script/gi, "<\\/script")}<\/script>`;
    html = html.replace(
      /<script\b[^>]*\bsrc=["'][^"']*ant-canvas(?:\.bundle|\.iife)?\.js["'][^>]*>\s*<\/script>/gi,
      () => inlineTag
    );
  }
  // Always emit our fixed strict-CSP prologue FIRST before any untrusted bytes so
  // comment/raw-text `<head>` patterns cannot disable CSP.
  let headExtras = "";
  let bodyHtml = html;
  if (/<(?:html|head|body)\b/i.test(html)) {
    const headMatch = html.match(/<head\b[^>]*>([\s\S]*?)<\/head\s*>/i);
    if (headMatch) {
      const headBody = headMatch[1].replace(/<!--[\s\S]*?-->/g, "");
      // Preserve styles, titles, and inline scripts (without src=) while keeping our fixed CSP first.
      const safeTags = headBody.match(/<(?:style|title)\b[^>]*>[\s\S]*?<\/(?:style|title)\s*>|<script\b(?![^>]*\bsrc\s*=)[^>]*>[\s\S]*?<\/script\s*>/gi);
      if (safeTags) headExtras = safeTags.join("\n");
    }
    const bodyMatch = html.match(/<body\b[^>]*>([\s\S]*?)<\/body\s*>/i);
    if (bodyMatch) {
      bodyHtml = bodyMatch[1].trim();
    } else {
      bodyHtml = html
        .replace(/<head\b[^>]*>[\s\S]*?<\/head\s*>/gi, "")
        .replace(/<\/?(?:html|head|body)\b[^>]*>/gi, "")
        .trim();
    }
  }
  return `<!doctype html><html><head><meta charset="utf-8">${ARTIFACT_CSP}${headExtras}</head><body>${bodyHtml}</body></html>`;
}

export function splitLines(text) {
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
export function highlightIntralinePair(oldText, newText) {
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

export function findOverlappingLock(locks, startLine, endLine) {
  if (!Array.isArray(locks) || !locks.length) return null;
  return locks.find((l) => l.startLine <= endLine && l.endLine >= startLine) || null;
}

export function isAgentsFilename(path) {
  return path === "AGENTS.md" || path === "agents.md";
}

export function formatRelativeTime(value) {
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

export async function copyPlainText(text) {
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

export function lineOffsetInText(text, lineNumber) {
  if (!text || lineNumber <= 1) return 0;
  const lines = String(text).split("\n");
  let pos = 0;
  const target = Math.min(lineNumber - 1, lines.length);
  for (let i = 0; i < target; i++) {
    pos += lines[i].length + 1;
  }
  return pos;
}

export function normalizeProtectedPath(raw) {
  let s = String(raw || "").trim().replace(/\\/g, "/");
  while (s.startsWith("./")) s = s.slice(2);
  while (s.startsWith("/")) s = s.slice(1);
  return s;
}

export function normalizeProtectedPattern(raw) {
  let s = normalizeProtectedPath(raw);
  if (s.endsWith("/")) s = `${s}**`;
  return s;
}

// Memoized O(P * T) glob matcher matching Swift PermissionStore.globMatch (no regex, zero ReDoS).
export function globMatch(rawPattern, rawPath) {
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

export function matchProtectedPattern(path, pattern) {
  return globMatch(pattern, path);
}
