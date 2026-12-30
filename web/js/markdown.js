/* Renders streaming model output as safe HTML: Markdown, links, inline images,
 * and reasoning blocks. No external dependencies. */

import { ICONS } from "./icons.js";
import { renderCanvas, renderStreamingSkeleton, hydrateAll } from "../vendor/ant-canvas.esm.js";

export { hydrateAll as hydrateMarkdown };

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
    const base = typeof window !== "undefined" ? window.location.origin : "http://localhost";
    const u = new URL(s, base);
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

/** Returns { href, display } when raw text consists solely of a valid http:// or https:// URL. */
export function extractSoleWebURL(raw) {
  const trimmed = String(raw || "").trim();
  if (!trimmed || /\s/.test(trimmed) || !/^https?:\/\//i.test(trimmed)) return null;
  try {
    const u = new URL(trimmed);
    if ((u.protocol !== "http:" && u.protocol !== "https:") || !u.hostname) return null;
  } catch {
    return null;
  }
  const safe = sanitizeURL(trimmed);
  if (!safe) return null;
  return { href: safe, display: trimmed };
}

/** Returns the newest meaningful line of a streaming thought for the live working bar. */
export function extractLatestThoughtLine(rawThinking, maxChars = 140) {
  const lines = String(rawThinking || "")
    .replace(/\r\n?/g, "\n")
    .split("\n");
  for (let i = lines.length - 1; i >= 0; i--) {
    let cleaned = lines[i]
      .trim()
      .replace(/^```.*$/, "")
      .replace(/^#{1,6}\s+/, "")
      .replace(/^>\s*/, "")
      .replace(/^[-*•]\s+/, "")
      .replace(/\*\*/g, "")
      .replace(/`+/g, "")
      .replace(/\s+/g, " ")
      .trim();
    if (cleaned.length < 4) continue;
    if (cleaned.length > maxChars) {
      cleaned = cleaned.slice(0, maxChars - 3).trimEnd() + "...";
    }
    return cleaned;
  }
  return "";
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

  // When the prompt prefills <think>, the output starts inside the reasoning and only </think> arrives.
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

/** Turns a finished reasoning heading or sentence into a short status label. */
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
 * Picks a finished one-line status from a live reasoning stream. Skips the
 * half-written trailing clause so the label doesn't jitter while tokens arrive.
 */
export function extractThinkingStatus(rawThinking, maxChars = 140) {
  const text = String(rawThinking || "");
  if (text.length < 24) return "";

  // 1. Prefer the last finished heading or bold section title, such as "### 1. Cancellation" or "**SSE Parser**:".
  const headingMatches = [
    ...text.matchAll(/(?:^|\n)\s*(?:#{1,4}\s+([^\n]{6,140})\n|(?:[-*•]|\d+[.)])?\s*\*\*([^*\n]{6,120})\*\*(?:\s*[:.-]\s+\S|\s*\n))/g),
  ];
  for (let i = headingMatches.length - 1; i >= 0; i--) {
    const rawHeading = headingMatches[i][1] || headingMatches[i][2];
    const cleaned = cleanThinkingPhrase(rawHeading, maxChars);
    if (cleaned) return cleaned;
  }

  // 2. Otherwise use finished sentences or lines only, never the open fragment at the end.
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

/** Lightweight zero-dependency syntax highlighter for common languages.
 *  Tokenizes strings and comments in a single left-to-right pass on raw text before escaping HTML,
 *  so URLs inside strings and HTML entities (like &#39;) are never corrupted. */
export function highlightCode(rawCode, lang = "") {
  const l = String(lang || "").toLowerCase();
  const raw = String(rawCode || "");
  const supported = new Set([
    "swift", "js", "javascript", "ts", "typescript", "tsx", "jsx",
    "py", "python", "sh", "bash", "zsh", "shell", "console",
    "json", "yaml", "yml", "toml", "css",
    "rs", "rust", "go", "c", "cpp", "h", "hpp", "java", "kt", "kotlin", "sql",
  ]);
  if (!supported.has(l) || raw.length > 24000) return escapeHTML(raw);

  const slots = [];
  const encodeSlot = (idx) => {
    // Encode digits into Private Use Area codepoints (U+E010..U+E019) so no ASCII
    // letter, digit, or word-boundary regex can ever match a placeholder.
    const digits = String(idx).split("").map((d) => String.fromCharCode(0xe010 + Number(d))).join("");
    return `\ue000${digits}\ue001`;
  };
  const decodeSlot = (encoded) => {
    let n = 0;
    for (let i = 0; i < encoded.length; i++) {
      n = n * 10 + (encoded.charCodeAt(i) - 0xe010);
    }
    return n;
  };
  const holdRaw = (cls, text) => {
    const idx = slots.length;
    slots.push(cls ? `<span class="tok-${cls}">${escapeHTML(text)}</span>` : escapeHTML(text));
    return encodeSlot(idx);
  };
  const holdEscaped = (cls, escapedText) => {
    const idx = slots.length;
    slots.push(cls ? `<span class="tok-${cls}">${escapedText}</span>` : escapedText);
    return encodeSlot(idx);
  };

  let s = raw;
  if (l === "json") {
    s = s.replace(/"(?:\\.|[^"\\])*"(?=\s*:)|"(?:\\.|[^"\\])*"/g, (m, _off, str) => {
      const end = _off + m.length;
      const isKey = /^\s*:/.test(str.slice(end));
      return holdRaw(isKey ? "key" : "str", m);
    });
    s = escapeHTML(s);
    s = s.replace(/\b(true|false|null)\b/g, (m) => holdEscaped("kw", m));
    s = s.replace(/(?<![&#\w])-?\b\d+(?:\.\d+)?\b/g, (m) => holdEscaped("num", m));
  } else if (l === "yaml" || l === "yml" || l === "toml") {
    s = s.replace(/"(?:\\.|[^"\\\n])*"|'(?:[^'\n]|'')*'|#[^\n]*/g, (m) =>
      holdRaw(m.startsWith("#") ? "com" : "str", m)
    );
    s = escapeHTML(s);
    s = s.replace(/&(?:#\d+|#x[\da-fA-F]+|[a-zA-Z]+);/g, (m) => holdEscaped(null, m));
    s = s.replace(/^(\s*[\w.-]+)(?=\s*[:=])/gm, (_, k) => holdEscaped("key", k));
    s = s.replace(/\b(true|false|null)\b/g, (m) => holdEscaped("kw", m));
    s = s.replace(/\b-?\d+(?:\.\d+)?\b/g, (m) => holdEscaped("num", m));
  } else if (l === "sh" || l === "bash" || l === "zsh" || l === "shell" || l === "console") {
    s = s.replace(/"(?:\\.|[^"\\])*"|'[^']*'|(?<=^|\s)#[^\n]*/gm, (m) =>
      holdRaw(m.startsWith("#") ? "com" : "str", m)
    );
    s = escapeHTML(s);
    s = s.replace(/&(?:#\d+|#x[\da-fA-F]+|[a-zA-Z]+);/g, (m) => holdEscaped(null, m));
    s = s.replace(/^(\$\s+)/gm, (m) => holdEscaped("com", m));
    s = s.replace(/\b(if|then|else|fi|for|do|done|while|case|esac|export|local|return|echo|cd|set|curl|brew|git|swift|da|desertant)\b/g, (m) => holdEscaped("kw", m));
    s = s.replace(/(\s--?[a-zA-Z0-9-]+)/g, (m) => holdEscaped("flag", m));
  } else if (l === "css") {
    s = s.replace(/\/\*[\s\S]*?\*\/|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'/g, (m) =>
      holdRaw(m.startsWith("/*") ? "com" : "str", m)
    );
    s = escapeHTML(s);
    s = s.replace(/&(?:#\d+|#x[\da-fA-F]+|[a-zA-Z]+);/g, (m) => holdEscaped(null, m));
    s = s.replace(/(--[\w-]+|@[a-zA-Z-]+)/g, (m) => holdEscaped("kw", m));
    s = s.replace(/\b(\d+(?:\.\d+)?(?:px|rem|em|vh|vw|%|ms|s)?)\b/g, (m) => holdEscaped("num", m));
  } else if (l === "py" || l === "python") {
    s = s.replace(/"""[\s\S]*?"""|'''[\s\S]*?'''|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|#[^\n]*/g, (m) =>
      holdRaw(m.startsWith("#") ? "com" : "str", m)
    );
    s = escapeHTML(s);
    s = s.replace(/&(?:#\d+|#x[\da-fA-F]+|[a-zA-Z]+);/g, (m) => holdEscaped(null, m));
    const pyKwRe = /\b(import|from|as|def|class|async|await|try|except|finally|raise|return|if|elif|else|for|while|in|break|continue|pass|with|yield|lambda|and|or|not|is|True|False|None|self)\b/g;
    s = s.replace(pyKwRe, (m) => holdEscaped("kw", m));
    s = s.replace(/\b([A-Z][A-Za-z0-9_]{1,})\b/g, (m) => holdEscaped("type", m));
    s = s.replace(/\b(\d+(?:\.\d+)?)\b/g, (m) => holdEscaped("num", m));
  } else {
    // C-like / Swift / JS / TS / Rust / Go / Java / Kotlin / SQL: single-pass comments + strings.
    s = s.replace(/\/\*[\s\S]*?\*\/|\/\/[^\n]*|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`(?:\\.|[^`\\])*`/g, (m) =>
      holdRaw(m.startsWith("/*") || m.startsWith("//") ? "com" : "str", m)
    );
    s = escapeHTML(s);
    s = s.replace(/&(?:#\d+|#x[\da-fA-F]+|[a-zA-Z]+);/g, (m) => holdEscaped(null, m));
    const kwRe = /\b(import|export|from|default|as|const|let|var|func|function|def|fn|class|struct|enum|actor|protocol|interface|type|extension|impl|trait|pub|public|private|internal|fileprivate|static|final|async|await|try|catch|throw|throws|return|if|else|guard|switch|case|for|while|in|break|continue|new|true|false|nil|null|undefined|None|True|False|self|Self|this|super|mut|where|defer|yield|SELECT|FROM|WHERE|JOIN|ORDER|GROUP|LIMIT|INSERT|UPDATE|DELETE)\b/g;
    s = s.replace(kwRe, (m) => holdEscaped("kw", m));
    s = s.replace(/\b([A-Z][A-Za-z0-9_]{1,})\b/g, (m) => holdEscaped("type", m));
    s = s.replace(/\b(\d+(?:\.\d+)?)\b/g, (m) => holdEscaped("num", m));
  }

  return s.replace(/\ue000([\ue010-\ue019]+)\ue001/g, (_, enc) => slots[decodeSlot(enc)] || "");
}

/** Renders inline Markdown: code, images, links, reference links, bold, italic, strikethrough, bare URLs. */
export function renderInline(text, refLinks = null) {
  const placeholders = [];
  const hold = (html) => {
    const idx = placeholders.length;
    placeholders.push(html);
    return `\u0000P${idx}\u0000`;
  };

  let s = String(text || "");

  // 1. Inline code spans first so contents are never parsed as Markdown or URLs.
  // When the whole span is an http(s) URL, render it as a link still styled as code.
  s = s.replace(/`([^`\n]+)`/g, (_, code) => {
    const soleURL = extractSoleWebURL(code);
    if (soleURL) {
      return hold(
        `<a class="md-code-link" href="${escapeHTML(soleURL.href)}" target="_blank" rel="noopener noreferrer">` +
          `<code>${escapeHTML(soleURL.display)}</code>${ICONS.externalLink}` +
        `</a>`
      );
    }
    return hold(`<code>${escapeHTML(code)}</code>`);
  });

  // 2. Inline images: ![alt](url)
  s = s.replace(/!\[([^\]]*)\]\(([^)\s]+)(?:\s+"([^"]*)")?\)/g, (_, alt, rawURL, title) => {
    const url = sanitizeURL(rawURL, { allowDataImage: true });
    if (!url) return alt || rawURL;
    return hold(renderImageFigure(url, alt || title || ""));
  });

  // 3. Markdown links: [label](url)
  // URLs may contain one level of balanced parentheses, e.g. Wikipedia links or javascript:f(1).
  s = s.replace(/\[([^\]]+)\]\(((?:[^()\s]|\([^()\s]*\))+)(?:\s+"([^"]*)")?\)/g, (_, label, rawURL, title) => {
    const url = sanitizeURL(rawURL);
    if (!url) return label;
    const titleAttr = title ? ` title="${escapeHTML(title)}"` : "";
    const inner = renderInlineFormatting(escapeHTML(label));
    return hold(`<a href="${escapeHTML(url)}" target="_blank" rel="noopener noreferrer"${titleAttr}>${inner}${ICONS.externalLink}</a>`);
  });

  // 3b. Reference links: [label][ref] or [label][]
  if (refLinks && refLinks.size > 0) {
    s = s.replace(/\[([^\]]+)\]\[([^\]]*)\]/g, (full, label, refId) => {
      const key = (refId || label).trim().toLowerCase();
      const rawURL = refLinks.get(key);
      if (!rawURL) return full;
      const url = sanitizeURL(rawURL);
      if (!url) return label;
      const inner = renderInlineFormatting(escapeHTML(label));
      return hold(`<a href="${escapeHTML(url)}" target="_blank" rel="noopener noreferrer">${inner}${ICONS.externalLink}</a>`);
    });
  }

  // 4. Bare URLs before HTML-escaping so query `&` and surrounding quotes are never double-escaped.
  s = s.replace(BARE_URL_RE, (match) => {
    let url = match;
    let trail = "";
    while (/[.,;:!?)"'<>]$/.test(url)) {
      if (url.endsWith(")") && (url.match(/\(/g) || []).length >= (url.match(/\)/g) || []).length) break;
      trail = url.slice(-1) + trail;
      url = url.slice(0, -1);
    }
    const safe = sanitizeURL(url);
    if (!safe) return match;
    return hold(`<a href="${escapeHTML(safe)}" target="_blank" rel="noopener noreferrer">${escapeHTML(url)}${ICONS.externalLink}</a>`) + trail;
  });

  // Escape remaining raw HTML before inline formatting.
  s = escapeHTML(s);

  // 5. Formatting (bold, italic, strikethrough).
  s = renderInlineFormatting(s);

  // Restore placeholders iteratively so nested inline code inside links resolves cleanly.
  let guard = 0;
  while (/\u0000P\d+\u0000/.test(s) && guard++ < 4) {
    s = s.replace(/\u0000P(\d+)\u0000/g, (_, idx) => placeholders[Number(idx)] || "");
  }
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
  const raw = String(text || "");
  const out = [];
  let lastIndex = 0;
  BARE_URL_RE.lastIndex = 0;
  let m;
  while ((m = BARE_URL_RE.exec(raw)) !== null) {
    if (m.index > lastIndex) {
      out.push(escapeHTML(raw.slice(lastIndex, m.index)));
    }
    let url = m[0];
    let trail = "";
    while (/[.,;:!?)"'<>]$/.test(url)) {
      if (url.endsWith(")") && (url.match(/\(/g) || []).length >= (url.match(/\)/g) || []).length) break;
      trail = url.slice(-1) + trail;
      url = url.slice(0, -1);
    }
    const safe = sanitizeURL(url);
    if (safe) {
      out.push(`<a href="${escapeHTML(safe)}" target="_blank" rel="noopener noreferrer">${escapeHTML(url)}</a>${escapeHTML(trail)}`);
    } else {
      out.push(escapeHTML(m[0]));
    }
    lastIndex = m.index + m[0].length;
  }
  if (lastIndex < raw.length) {
    out.push(escapeHTML(raw.slice(lastIndex)));
  }
  return out.join("");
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
function renderList(lines, start, refLinks = null, options = {}) {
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
    let inner = renderMarkdown(body.join("\n"), refLinks, options);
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

/** Renders a full Markdown document to safe HTML. Pass `{ streaming: true }` while
 *  tokens are arriving to skip regex syntax highlighting until the turn settles. */
export function renderMarkdown(source, inheritedRefs = null, options = {}) {
  const isStreaming = Boolean(options?.streaming);
  const rawLines = String(source || "").replace(/\r\n/g, "\n").split("\n");
  const refLinks = new Map(inheritedRefs || []);
  const lines = [];
  let inRefFence = false;
  for (const l of rawLines) {
    if (FENCE_OPEN_RE.test(l)) inRefFence = !inRefFence;
    if (!inRefFence) {
      const refM = l.match(/^\s{0,3}\[([^\]]+)\]:\s*(\S+)(?:\s+.*)?$/);
      if (refM) {
        refLinks.set(refM[1].trim().toLowerCase(), refM[2].trim().replace(/^<|>$/g, ""));
        continue;
      }
    }
    lines.push(l);
  }
  const out = [];
  let i = 0;

  while (i < lines.length) {
    const line = lines[i];

    if (!line.trim()) {
      i++;
      continue;
    }

    // Fenced code block. An unclosed fence runs to the end, as it does mid-stream.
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
      const fenceClosed = i < lines.length;
      if (fenceClosed) i++;
      const lowerLang = lang.toLowerCase();
      if (lowerLang === "canvas" || lowerLang === "viz" || lowerLang === "chart") {
        const rawBlock = codeLines.join("\n");
        if (isStreaming && !fenceClosed) {
          out.push(renderStreamingSkeleton(rawBlock));
        } else {
          const isDark = typeof document !== "undefined" && document.documentElement.dataset.theme === "dark";
          const palette = (typeof document !== "undefined" && document.documentElement.dataset.canvasPalette) || "editorial";
          out.push(renderCanvas(rawBlock, { theme: { preset: isDark ? "dark" : "paper", palette } }));
        }
        continue;
      }
      const nonEmptyLines = codeLines.map((l) => l.trim()).filter(Boolean);
      const soleURLs = nonEmptyLines.length > 0 ? nonEmptyLines.map((l) => extractSoleWebURL(l)) : [];
      if (soleURLs.length > 0 && soleURLs.every(Boolean)) {
        const items = soleURLs
          .map(
            (u) =>
              `<li><a class="md-code-link" href="${escapeHTML(u.href)}" target="_blank" rel="noopener noreferrer">` +
                `<code>${escapeHTML(u.display)}</code>${ICONS.externalLink}` +
              `</a></li>`
          )
          .join("");
        out.push(`<ul class="md-url-list">${items}</ul>`);
        continue;
      }
      const rawCode = codeLines.join("\n");
      const highlightedCode = isStreaming ? escapeHTML(rawCode) : highlightCode(rawCode, lang);
      out.push(
        `<div class="md-code" data-tap-copy="code">` +
          `<div class="md-code-head">` +
            `<span class="md-code-lang">${escapeHTML(lang)}</span>` +
            `<button class="app-copy-btn" type="button" data-copy-code>${ICONS.copy}<span>Copy</span></button>` +
          `</div>` +
          `<pre><code>${highlightedCode}</code></pre>` +
        `</div>`
      );
      continue;
    }

    // Image URL alone on a line
    const loneURL = line.trim();
    if (/^(https?:\/\/[^\s]+|\/uploads\/[^\s]+)$/.test(loneURL) && isLikelyImageURL(loneURL)) {
      const safe = sanitizeURL(loneURL);
      if (safe) {
        out.push(renderImageFigure(safe, loneURL.split("/").pop() || ""));
        i++;
        continue;
      }
    }

    // Markdown image alone on a line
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

    const heading = line.match(/^(#{1,6})\s+(.+)$/);
    if (heading) {
      const level = Math.min(6, heading[1].length);
      out.push(`<h${level}>${renderInline(heading[2].trim(), refLinks)}</h${level}>`);
      i++;
      continue;
    }

    // GFM table
    if (line.includes("|") && i + 1 < lines.length && isTableSeparator(lines[i + 1])) {
      const headers = parseTableRow(line);
      i += 2;
      const rows = [];
      while (i < lines.length && lines[i].includes("|") && lines[i].trim() !== "") {
        rows.push(parseTableRow(lines[i]));
        i++;
      }
      const thead = `<thead><tr>${headers.map((h) => `<th>${renderInline(h, refLinks)}</th>`).join("")}</tr></thead>`;
      const tbody = `<tbody>${rows.map((r) => `<tr>${headers.map((_, idx) => `<td>${renderInline(r[idx] || "", refLinks)}</td>`).join("")}</tr>`).join("")}</tbody>`;
      out.push(`<div class="md-table-wrap"><table class="md-table">${thead}${tbody}</table></div>`);
      continue;
    }

    // Blockquote, or a GitHub-style callout: > [!NOTE], [!TIP], [!IMPORTANT], [!WARNING], [!CAUTION]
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
            `<div class="md-callout-body">${renderMarkdown(restLines.join("\n"), refLinks, options)}</div>` +
          `</div>`
        );
      } else {
        out.push(`<blockquote data-tap-copy="quote">${renderMarkdown(quoteLines.join("\n"), refLinks, options)}</blockquote>`);
      }
      continue;
    }

    if (LIST_ITEM_RE.test(line)) {
      const list = renderList(lines, i, refLinks, options);
      out.push(list.html);
      i = list.next;
      continue;
    }

    // Paragraph: consecutive lines that start no other block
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
    out.push(`<p>${para.map((l) => renderInline(l, refLinks)).join("<br>")}</p>`);
  }

  return out.join("\n");
}
