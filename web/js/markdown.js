/* Safe, lightweight Markdown, URL, inline image, and reasoning-block renderer.
 * Designed for streaming LLM output with zero external dependencies. */

import { ICONS } from "./icons.js";

const IMAGE_EXT_RE = /\.(png|jpe?g|webp|gif|svg|avif)(\?[^#\s]*)?(#[^\s]*)?$/i;
const BARE_URL_RE = /(?:https?:\/\/[^\s<>()]+|www\.[^\s<>()]+)/g;

export function escapeHTML(str) {
  return String(str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

/** Validates URLs for links and images, blocking javascript: and unsafe schemes. */
export function sanitizeURL(raw, { allowDataImage = false } = {}) {
  const s = String(raw || "").trim();
  if (!s) return null;
  if (s.startsWith("/uploads/") || s.startsWith("/assets/")) return s;
  if (allowDataImage && /^data:image\/(png|jpeg|jpg|webp|gif);base64,[a-zA-Z0-9+/=]+$/.test(s)) {
    return s;
  }
  if (/^www\./i.test(s)) return "https://" + s;
  try {
    const u = new URL(s, window.location.origin);
    if (u.protocol === "http:" || u.protocol === "https:" || u.protocol === "mailto:") {
      return s;
    }
  } catch {
    return null;
  }
  return null;
}

export function isLikelyImageURL(url) {
  if (!url) return false;
  if (url.startsWith("data:image/")) return true;
  if (url.startsWith("/uploads/")) return IMAGE_EXT_RE.test(url);
  return IMAGE_EXT_RE.test(url);
}

const FRAMING_TOKENS = [
  "<|start|>assistant<|channel|>final<|message|>",
  "<|channel|>final<|message|>",
  "<|start|>assistant",
  "<|message_model|><|content_text|>",
  "<|message_model|>",
  "<|content_text|>",
  "<|end_message|>",
  "<|content_model_end_sampling|>",
  "<|im_end|>",
  "<|endoftext|>",
  "<turn|>",
  "<eos>",
  "</s>",
  "<|end|>",
  "<|return|>",
];

/** Splits reasoning tags (<think>...</think>, <|thought|>...<|/thought|>,
 *  Gemma <|channel>thought...<channel|>, Inkling <|content_thinking|>...<|end_message|>,
 *  Harmony <|channel|>analysis<|message|>...<|end|>, and prompt-prefilled ...</think>)
 *  from the visible answer, even while the closing tag has not arrived yet. */
export function splitReasoning(raw) {
  const text = String(raw || "");
  if (!text) return { thinking: "", thinkingOpen: false, answer: "" };

  const patterns = [
    { open: "<think>", close: "</think>" },
    { open: "<thought>", close: "</thought>" },
    { open: "<|thought|>", close: "<|/thought|>" },
    { open: "<|channel>thought\n", close: "<channel|>" },
    { open: "<|channel>thought", close: "<channel|>" },
    { open: "<|start|>assistant<|channel|>analysis<|message|>", close: "<|end|>" },
    { open: "<|channel|>analysis<|message|>", close: "<|end|>" },
    { open: "<|message_model|><|content_thinking|>", close: "<|end_message|>" },
    { open: "<|content_thinking|>", close: "<|end_message|>" },
  ];

  let remaining = text;
  const thinkingParts = [];
  let thinkingOpen = false;

  // Handle prompt-prefilled <think> where model text starts inside thinking and closes with </think>
  const closeThinkIdx = remaining.indexOf("</think>");
  if (closeThinkIdx !== -1) {
    const openThinkIdx = remaining.indexOf("<think>");
    if (openThinkIdx === -1 || closeThinkIdx < openThinkIdx) {
      thinkingParts.push(remaining.slice(0, closeThinkIdx));
      remaining = remaining.slice(closeThinkIdx + "</think>".length);
    }
  }

  for (const { open, close } of patterns) {
    while (true) {
      const start = remaining.indexOf(open);
      if (start === -1) break;
      const afterOpen = start + open.length;
      const end = remaining.indexOf(close, afterOpen);
      if (end === -1) {
        thinkingParts.push(remaining.slice(afterOpen));
        remaining = remaining.slice(0, start);
        thinkingOpen = true;
        break;
      } else {
        thinkingParts.push(remaining.slice(afterOpen, end));
        remaining = remaining.slice(0, start) + remaining.slice(end + close.length);
      }
    }
  }

  for (const tok of FRAMING_TOKENS) {
    if (remaining.includes(tok)) {
      remaining = remaining.split(tok).join("");
    }
  }

  return {
    thinking: thinkingParts.join("\n").trim(),
    thinkingOpen,
    answer: remaining.replace(/^\s+/, ""),
  };
}

/** Cleans a completed reasoning heading or sentence into a calm, self-contained milestone label. */
function cleanThinkingPhrase(raw, maxChars) {
  let phrase = String(raw || "")
    .replace(/^#{1,6}\s+/, "")
    .replace(/^[-*•\d.)\s]+/, "")
    .replace(
      /^(?:(?:okay|ok|alright|well|hmm|wait|so|actually|also|first|second|third|next|now|finally|then)[,:\s]+)+/i,
      ""
    )
    .replace(
      /^(?:the user (?:asks|wants|provided|is asking|needs)(?:\s+(?:me\s+)?(?:to|for|a|an|how\s+to))?|let'?s|let me|i (?:should|need to|will|'ll|can|must|want to|am going to)|we (?:can|should|have to|need to|will|'ll|must)|need (?:to )?(?:maybe )?(?:mention|consider|include|check|verify|explain|clarify|flag|answer|be careful)|maybe (?:we can|i should|mention|include))\s*:?\s*/i,
      ""
    )
    .replace(/\*\*/g, "")
    .replace(/`+/g, "")
    .replace(/[.?!;:]+$/, "")
    .replace(/\s+/g, " ")
    .trim();

  phrase = phrase.replace(
    /\s+\b(?:a|an|the|to|for|with|and|or|of|in|on|at|by|from|that|which|as|is|are|be|into|about)$/i,
    ""
  ).trim();

  if (phrase.length < 10) return "";
  if (/^(?:see|think|check this|look at this|do this|start|begin)$/i.test(phrase)) return "";

  phrase = phrase.charAt(0).toUpperCase() + phrase.slice(1);
  if (phrase.length > maxChars) {
    const cut = phrase.slice(0, maxChars - 3);
    const sp = cut.lastIndexOf(" ");
    let trimmed = sp >= 18 ? cut.slice(0, sp) : cut.trimEnd();
    trimmed = trimmed.replace(
      /\s+\b(?:a|an|the|to|for|with|and|or|of|in|on|at|by|from|that|which|as|is|are|be)$/i,
      ""
    );
    phrase = trimmed + "...";
  }
  return phrase;
}

/**
 * Extracts a calm, completed 1-line milestone from a live reasoning stream.
 * Never returns the currently streaming half-written trailing clause, avoiding width/text jitter.
 */
export function extractThinkingStatus(rawThinking, maxChars = 140) {
  const text = String(rawThinking || "");
  if (text.length < 24) return "";

  // 1. Prefer completed Markdown headings or bold section titles (e.g. "### 1. Cancellation\n" or "**SSE Parser**:")
  const headingMatches = [
    ...text.matchAll(/(?:^|\n)\s*(?:#{1,4}\s+([^\n]{6,140})\n|(?:[-*•]|\d+[.)])?\s*\*\*([^*\n]{6,120})\*\*(?:\s*[:.-]\s+\S|\s*\n))/g),
  ];
  for (let i = headingMatches.length - 1; i >= 0; i--) {
    const rawHeading = headingMatches[i][1] || headingMatches[i][2];
    const cleaned = cleanThinkingPhrase(rawHeading, maxChars);
    if (cleaned) return cleaned;
  }

  // 2. Otherwise inspect ONLY completed sentences or completed lines (ignore trailing open fragment)
  let settled = "";
  const lastNewline = text.lastIndexOf("\n");
  const punctRe = /[.?!](?=\s|$)/g;
  let lastPunctEnd = -1;
  let m;
  while ((m = punctRe.exec(text)) !== null) {
    lastPunctEnd = m.index + 1;
  }
  const cutAt = Math.max(lastNewline, lastPunctEnd);
  if (cutAt < 14) return "";
  settled = text.slice(0, cutAt).trim();

  const candidates = settled
    .split(/\n+|(?<=[.?!])\s+/)
    .map((s) => s.trim())
    .filter((s) => s.length >= 16 && !/^```/.test(s));

  for (let i = candidates.length - 1; i >= 0; i--) {
    const cleaned = cleanThinkingPhrase(candidates[i], maxChars);
    if (cleaned) return cleaned;
  }
  return "";
}

/** Renders inline Markdown: code, images, links, bold, italic, strikethrough, bare URLs. */
export function renderInline(text) {
  const placeholders = [];
  const hold = (html) => {
    const idx = placeholders.length;
    placeholders.push(html);
    return `\u0000P${idx}\u0000`;
  };

  let s = String(text || "");

  // 1. Inline code spans first so contents are never parsed as Markdown or URLs.
  s = s.replace(/`([^`\n]+)`/g, (_, code) => hold(`<code>${escapeHTML(code)}</code>`));

  // 2. Inline images: ![alt](url)
  s = s.replace(/!\[([^\]]*)\]\(([^)\s]+)(?:\s+"([^"]*)")?\)/g, (_, alt, rawURL, title) => {
    const url = sanitizeURL(rawURL, { allowDataImage: true });
    if (!url) return escapeHTML(alt || rawURL);
    return hold(renderImageFigure(url, alt || title || ""));
  });

  // 3. Markdown links: [label](url)
  // URLs may contain one level of balanced parentheses, e.g. Wikipedia links or javascript:f(1).
  s = s.replace(/\[([^\]]+)\]\(((?:[^()\s]|\([^()\s]*\))+)(?:\s+"([^"]*)")?\)/g, (_, label, rawURL, title) => {
    const url = sanitizeURL(rawURL);
    if (!url) return escapeHTML(label);
    const titleAttr = title ? ` title="${escapeHTML(title)}"` : "";
    const inner = renderInlineFormatting(escapeHTML(label));
    return hold(`<a href="${escapeHTML(url)}" target="_blank" rel="noopener noreferrer"${titleAttr}>${inner}${ICONS.externalLink}</a>`);
  });

  // Escape remaining raw HTML before bare URL detection and inline formatting.
  s = escapeHTML(s);

  // 4. Bare URLs (strip trailing sentence punctuation cleanly).
  s = s.replace(BARE_URL_RE, (match) => {
    let url = match;
    let trail = "";
    while (/[.,;:!?)]$/.test(url)) {
      if (url.endsWith(")") && (url.match(/\(/g) || []).length >= (url.match(/\)/g) || []).length) break;
      trail = url.slice(-1) + trail;
      url = url.slice(0, -1);
    }
    const safe = sanitizeURL(url);
    if (!safe) return match;
    return hold(`<a href="${escapeHTML(safe)}" target="_blank" rel="noopener noreferrer">${escapeHTML(url)}${ICONS.externalLink}</a>`) + trail;
  });

  // 5. Formatting (bold, italic, strikethrough).
  s = renderInlineFormatting(s);

  // Restore placeholders.
  s = s.replace(/\u0000P(\d+)\u0000/g, (_, idx) => placeholders[Number(idx)] || "");
  return s;
}

function renderInlineFormatting(escaped) {
  return escaped
    .replace(/\*\*([^*\n]+)\*\*/g, "<strong>$1</strong>")
    .replace(/__([^_\n]+)__/g, "<strong>$1</strong>")
    .replace(/~~([^~\n]+)~~/g, "<del>$1</del>")
    .replace(/(^|[\s(>])\*([^*\n]+)\*(?=[\s.,;:!?)]|$)/g, "$1<em>$2</em>")
    .replace(/(^|[\s(>])_([^_\n]+)_(?=[\s.,;:!?)]|$)/g, "$1<em>$2</em>");
}

/** True for images served by this page itself, which load without telling anyone else. */
function isLocalImageURL(url) {
  return url.startsWith("/uploads/") || url.startsWith("/assets/") || url.startsWith("data:image/");
}

function renderImageFigure(url, alt) {
  const safeURL = escapeHTML(url);
  const safeAlt = escapeHTML(alt);
  if (!isLocalImageURL(url)) {
    // Model output can be steered by a file or tool result. An auto-loading remote image
    // would send whatever the model put in its URL to that server, so show a link instead.
    const label = safeAlt || safeURL;
    return `<figure class="md-figure"><a class="md-img-fallback" href="${safeURL}" target="_blank" rel="noopener noreferrer">${ICONS.image}<span>${label}</span>${ICONS.externalLink}</a></figure>`;
  }
  const caption = alt ? `<figcaption class="md-figcaption">${safeAlt}</figcaption>` : "";
  return `<figure class="md-figure"><div class="md-img-wrap"><img class="md-img is-loading" src="${safeURL}" alt="${safeAlt}" loading="lazy" decoding="async" data-lightbox-src="${safeURL}" data-lightbox-alt="${safeAlt}"></div>${caption}</figure>`;
}

/** Auto-links bare URLs inside plain user bubbles without interpreting Markdown syntax. */
export function renderUserText(text) {
  const escaped = escapeHTML(text);
  return escaped.replace(BARE_URL_RE, (match) => {
    let url = match;
    let trail = "";
    while (/[.,;:!?)]$/.test(url)) {
      if (url.endsWith(")") && (url.match(/\(/g) || []).length >= (url.match(/\)/g) || []).length) break;
      trail = url.slice(-1) + trail;
      url = url.slice(0, -1);
    }
    const safe = sanitizeURL(url);
    if (!safe) return match;
    return `<a href="${escapeHTML(safe)}" target="_blank" rel="noopener noreferrer">${escapeHTML(url)}</a>${trail}`;
  });
}

function parseTableRow(line) {
  let trimmed = line.trim();
  if (trimmed.startsWith("|")) trimmed = trimmed.slice(1);
  if (trimmed.endsWith("|")) trimmed = trimmed.slice(0, -1);
  return trimmed.split("|").map((c) => c.trim());
}

function isTableSeparator(line) {
  const t = line.trim();
  return /^\|?(\s*:?-+:?\s*\|)+\s*:?-+:?\s*\|?$/.test(t);
}

// Opening code fence: up to 3 spaces of indent, ``` or ~~~ (or longer), optional info string.
const FENCE_OPEN_RE = /^ {0,3}(`{3,}|~{3,})\s*([a-zA-Z0-9_+#.-]*)[^`]*$/;
const LIST_ITEM_RE = /^(\s*)([-*+]|\d+\.)(\s+)(.*)$/;

function leadingSpaces(line) {
  return line.length - line.replace(/^\s+/, "").length;
}

/** Renders a (possibly nested) list starting at lines[start]. Items own every following
 *  line indented deeper than their marker, so nested lists and indented code fences
 *  inside list items render as children instead of flattening. */
function renderList(lines, start) {
  const first = lines[start].match(LIST_ITEM_RE);
  const baseIndent = first[1].length;
  const ordered = /\d/.test(first[2]);
  const firstNum = ordered ? parseInt(first[2], 10) || 1 : 1;
  const items = [];
  let loose = false;
  let i = start;

  while (i < lines.length) {
    const m = lines[i].match(LIST_ITEM_RE);
    if (!m || m[1].length !== baseIndent || /\d/.test(m[2]) !== ordered) break;
    const contentIndent = m[1].length + m[2].length + m[3].length;
    const body = [m[4]];
    i++;
    while (i < lines.length) {
      const l = lines[i];
      if (!l.trim()) {
        let j = i + 1;
        while (j < lines.length && !lines[j].trim()) j++;
        if (j < lines.length && leadingSpaces(lines[j]) > baseIndent) {
          for (let k = i; k < j; k++) body.push("");
          loose = true;
          i = j;
          continue;
        }
        break;
      }
      const ind = leadingSpaces(l);
      if (ind <= baseIndent) break;
      body.push(l.slice(Math.min(ind, contentIndent)));
      i++;
    }
    items.push(body);
    // Blank lines between sibling items keep the same list.
    let j = i;
    while (j < lines.length && !lines[j].trim()) j++;
    if (j > i && j < lines.length) {
      const next = lines[j].match(LIST_ITEM_RE);
      if (next && next[1].length === baseIndent && /\d/.test(next[2]) === ordered) {
        loose = true;
        i = j;
      }
    }
  }

  const html = items.map((body) => {
    const task = body[0].match(/^\[( |x|X)\]\s+(.*)$/);
    if (task) body = [task[2], ...body.slice(1)];
    let inner = renderMarkdown(body.join("\n"));
    if (!loose || !inner.includes("\n")) inner = inner.replace(/^<p>([\s\S]*?)<\/p>/, "$1");
    if (task) {
      const checked = task[1].toLowerCase() === "x" ? " checked" : "";
      return `<li class="md-task-item"><label class="app-check"><input type="checkbox" disabled${checked}><span>${inner}</span></label></li>`;
    }
    return `<li>${inner}</li>`;
  }).join("");

  const tag = ordered ? "ol" : "ul";
  const startAttr = ordered && firstNum !== 1 ? ` start="${firstNum}"` : "";
  return { html: `<${tag}${startAttr}>${html}</${tag}>`, next: i };
}

/** Renders full Markdown document to safe HTML. */
export function renderMarkdown(source) {
  const lines = String(source || "").replace(/\r\n/g, "\n").split("\n");
  const out = [];
  let i = 0;

  while (i < lines.length) {
    const line = lines[i];

    // Blank line
    if (!line.trim()) {
      i++;
      continue;
    }

    // Fenced code block (handles unclosed fences cleanly during streaming)
    const fence = line.match(FENCE_OPEN_RE);
    if (fence) {
      const fenceChar = fence[1][0];
      const fenceLen = fence[1].length;
      const fenceIndent = leadingSpaces(line);
      const lang = fence[2] || "text";
      const closeRE = new RegExp(`^\\s{0,3}${fenceChar === "`" ? "`" : "~"}{${fenceLen},}\\s*$`);
      const codeLines = [];
      i++;
      while (i < lines.length && !closeRE.test(lines[i])) {
        const l = lines[i];
        codeLines.push(l.slice(Math.min(fenceIndent, leadingSpaces(l))));
        i++;
      }
      if (i < lines.length) i++;
      const rawCode = codeLines.join("\n");
      const escapedCode = escapeHTML(rawCode);
      out.push(
        `<div class="md-code">` +
          `<div class="md-code-head">` +
            `<span class="md-code-lang">${escapeHTML(lang)}</span>` +
            `<button class="app-copy-btn" type="button" data-copy-code>${ICONS.copy}<span>Copy</span></button>` +
          `</div>` +
          `<pre><code>${escapedCode}</code></pre>` +
        `</div>`
      );
      continue;
    }

    // Standalone image URL on its own line
    const loneURL = line.trim();
    if (/^(https?:\/\/[^\s]+|\/uploads\/[^\s]+)$/.test(loneURL) && isLikelyImageURL(loneURL)) {
      const safe = sanitizeURL(loneURL);
      if (safe) {
        out.push(renderImageFigure(safe, loneURL.split("/").pop() || ""));
        i++;
        continue;
      }
    }

    // Standalone Markdown image on its own line
    const loneImg = loneURL.match(/^!\[([^\]]*)\]\(([^)\s]+)(?:\s+"([^"]*)")?\)$/);
    if (loneImg) {
      const safe = sanitizeURL(loneImg[2], { allowDataImage: true });
      if (safe) {
        out.push(renderImageFigure(safe, loneImg[1] || loneImg[3] || ""));
        i++;
        continue;
      }
    }

    // Horizontal rule
    if (/^\s*(?:[-*_]\s*){3,}$/.test(line)) {
      out.push("<hr>");
      i++;
      continue;
    }

    // Heading
    const heading = line.match(/^(#{1,6})\s+(.+)$/);
    if (heading) {
      const level = Math.min(4, heading[1].length);
      out.push(`<h${level}>${renderInline(heading[2].trim())}</h${level}>`);
      i++;
      continue;
    }

    // GFM Table
    if (line.includes("|") && i + 1 < lines.length && isTableSeparator(lines[i + 1])) {
      const headers = parseTableRow(line);
      i += 2;
      const rows = [];
      while (i < lines.length && lines[i].includes("|") && lines[i].trim() !== "") {
        rows.push(parseTableRow(lines[i]));
        i++;
      }
      const thead = `<thead><tr>${headers.map((h) => `<th>${renderInline(h)}</th>`).join("")}</tr></thead>`;
      const tbody = `<tbody>${rows.map((r) => `<tr>${headers.map((_, idx) => `<td>${renderInline(r[idx] || "")}</td>`).join("")}</tr>`).join("")}</tbody>`;
      out.push(`<div class="md-table-wrap"><table class="md-table">${thead}${tbody}</table></div>`);
      continue;
    }

    // Blockquote & GitHub-style callout alerts (> [!NOTE], > [!TIP], > [!IMPORTANT], > [!WARNING], > [!CAUTION])
    if (/^\s*>\s?/.test(line)) {
      const quoteLines = [];
      while (i < lines.length && /^\s*>\s?/.test(lines[i])) {
        quoteLines.push(lines[i].replace(/^\s*>\s?/, ""));
        i++;
      }
      const alertMatch = (quoteLines[0] || "").match(/^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*(.*)$/i);
      if (alertMatch) {
        const kind = alertMatch[1].toLowerCase();
        const title = alertMatch[1].charAt(0).toUpperCase() + alertMatch[1].slice(1).toLowerCase();
        const restLines = [alertMatch[2], ...quoteLines.slice(1)].filter((l, idx) => idx > 0 || l.trim() !== "");
        out.push(
          `<div class="md-callout md-callout--${kind}">` +
            `<div class="md-callout-title">${escapeHTML(title)}</div>` +
            `<div class="md-callout-body">${renderMarkdown(restLines.join("\n"))}</div>` +
          `</div>`
        );
      } else {
        out.push(`<blockquote>${renderMarkdown(quoteLines.join("\n"))}</blockquote>`);
      }
      continue;
    }

    // Lists (nested by indentation, with child blocks such as code fences)
    if (LIST_ITEM_RE.test(line)) {
      const list = renderList(lines, i);
      out.push(list.html);
      i = list.next;
      continue;
    }

    // Paragraph (collect consecutive non-block lines)
    const para = [line];
    i++;
    while (
      i < lines.length &&
      lines[i].trim() !== "" &&
      !FENCE_OPEN_RE.test(lines[i]) &&
      !/^#{1,6}\s+/.test(lines[i]) &&
      !/^\s*>\s?/.test(lines[i]) &&
      !/^\s*[-*+]\s+/.test(lines[i]) &&
      !/^\s*\d+\.\s+/.test(lines[i]) &&
      !/^\s*(?:[-*_]\s*){3,}$/.test(lines[i]) &&
      !(lines[i].includes("|") && i + 1 < lines.length && isTableSeparator(lines[i + 1]))
    ) {
      para.push(lines[i]);
      i++;
    }
    out.push(`<p>${para.map((l) => renderInline(l)).join("<br>")}</p>`);
  }

  return out.join("\n");
}
