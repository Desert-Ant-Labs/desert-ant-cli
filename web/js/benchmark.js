/* Benchmark view: runs standard prompts against the models on this machine and
 * draws the results as a Benchmark Card for PNG export. */

import { ICONS } from "./icons.js";
import { canvasToPNGBlob, slugify } from "./studio.js";
import { splitReasoning } from "./markdown.js";

const PP512_PROMPT =
  "You are reviewing a design note for a local inference engine that runs language models on laptops, desktops, and phones. Read the note below, then write a concise Swift struct summarizing the five key performance levers.\n\n" +
  "Design Note: Local Inference Memory and Scheduling.\n" +
  "Modern consumer hardware pairs high compute throughput with limited memory bandwidth and strict application memory budgets. On unified-memory Apple silicon laptops and desktop workstations, single-stream token generation is almost entirely bandwidth-bound: each forward pass reads every active model weight from memory to produce a single token unless multiple candidate tokens are verified in one pass. Reducing weight precision from 16 bits to mixed 3-bit and 4-bit representations cuts memory traffic by roughly four to five times while keeping sensitive boundary layers, attention projections, and output heads at higher precision to preserve accuracy on math, coding, and reasoning tasks.\n\n" +
  "Mapping weights directly from disk with read-only file-backed buffers keeps model weights out of dirty process memory. Operating systems can reclaim clean pages under memory pressure without swapping, while active dirty memory stays limited to the key-value cache, scratch activations, and runtime metadata. For long conversations and multi-step tool loops, retaining the key-value cache across turns avoids re-prefilling earlier system prompts, tool declarations, and prior tool results. Pure key-value models can rewind directly to the longest common token prefix, while hybrid state-space and linear-attention models can snapshot the system and tool prefix once and restore it whenever a conversation branches.\n\n" +
  "Speculative decoding breaks the one-token-per-pass barrier by drafting two to five candidate tokens with a lightweight native multi-token prediction head, an EAGLE draft layer, or a block drafter, then verifying the entire batch in a single target forward pass. Because modern GPUs have ample matrix arithmetic headroom compared to memory bandwidth, verifying four tokens costs nearly the same wall-clock time as decoding one token. Structured outputs such as source code, JSON schemas, and mathematical derivations achieve the highest draft acceptance rates, while open-ended creative prose shows lower acceptance. Finally, running greedy or seeded GPU sampling avoids host-device synchronization stalls on every generated token and keeps repeated benchmark runs reproducible across machines.\n\n" +
  "Summarize the five levers in a concise Swift struct with one-line comments.";

export const BENCH_PRESETS = [
  {
    id: "pp512",
    label: "pp512 / tg128",
    spec: "~512 in / 128 out",
    maxTokens: 128,
    prompt: PP512_PROMPT,
  },
  {
    id: "coding",
    label: "Coding",
    spec: "384 tok",
    maxTokens: 384,
    prompt: "Write a complete, production-ready Swift AsyncThrowingStream helper with cooperative cancellation, bounded buffering, and a short usage example.",
  },
  {
    id: "prose",
    label: "Prose",
    spec: "384 tok",
    maxTokens: 384,
    prompt: "Explain KV-cache quantization, speculative decoding, and unified memory bandwidth limits in clear engineering prose with concrete numbers.",
  },
  {
    id: "suite",
    label: "4-Prompt",
    spec: "code, math, json, prose × 256 tok",
    maxTokens: 256,
    prompts: [
      {
        name: "code",
        prompt: "Write a complete, production-ready C++17 implementation of a thread-safe LRU cache with O(1) get and put operations using std::list, std::unordered_map, and std::mutex, followed by a brief usage example.",
      },
      {
        name: "math",
        prompt: "Prove step by step by mathematical induction that for every positive integer n, the sum of the first n odd positive integers equals n^2. Then use that formula to compute the sum of all odd integers from 101 to 999 inclusive.",
      },
      {
        name: "json",
        prompt: "Return a valid JSON object describing a REST API specification for an inventory microservice with endpoints for list, create, update, and delete items. Include schemas for Item, ErrorResponse, and PaginatedList with realistic example values and HTTP status codes.",
      },
      {
        name: "prose",
        prompt: "Explain how CUDA Tensor Cores execute matrix multiply-accumulate operations, how warp-level MMA instructions map matrix fragments across threads, and why shared memory swizzling eliminates bank conflicts on modern NVIDIA GPUs.",
      },
    ],
  },
];

const CARD_FORMATS = {
  card: { id: "card", slug: "og", label: "Card 1200x630", width: 1200, height: 630 },
  landscape: { id: "landscape", slug: "16x9", label: "16:9", width: 1280, height: 720 },
  square: { id: "square", slug: "1x1", label: "1:1", width: 1080, height: 1080 },
  vertical: { id: "vertical", slug: "9x16", label: "9:16", width: 1080, height: 1920 },
};

function targetSlugWithEdition(target) {
  const modelSlug = slugify(target?.modelID || target?.displayName || "model");
  const rawEdition = String(target?.edition || "").trim();
  if (!rawEdition) return modelSlug;
  let edSlug = "";
  if (/^desert ant silver$/i.test(rawEdition) || /^silver$/i.test(rawEdition)) {
    edSlug = "silver";
  } else if (/^desert ant$/i.test(rawEdition) || /^standard$/i.test(rawEdition)) {
    edSlug = "standard";
  } else if (!/^local$/i.test(rawEdition)) {
    edSlug = slugify(rawEdition);
  }
  if (!edSlug || modelSlug === edSlug || modelSlug.endsWith(`-${edSlug}`)) {
    return modelSlug;
  }
  return `${modelSlug}-${edSlug}`;
}

function buildScorecardBaseName(target, { hardware, format, theme }) {
  const modelAndEdition = targetSlugWithEdition(target);
  const hwSlug = slugify(hardware || "on-device");
  const fmtSlug = CARD_FORMATS[format]?.slug || slugify(format || "og");
  const themeSlug = theme === "dark" ? "dark" : "light";
  return `desert-ant-bench-${modelAndEdition}-${hwSlug}-${fmtSlug}-${themeSlug}`;
}

const PALETTES = {
  light: {
    canvas: "#fbfaf4",
    stage: "#ffffff",
    sunken: "#f2f1eb",
    hairline: "rgba(14, 17, 19, 0.11)",
    ink: "#0e1113",
    secondary: "#38414a",
    mist: "#57606a",
    faint: "#7d868f",
    accent: "#1c525d",
    accentTint: "rgba(28, 82, 93, 0.12)",
    ok: "#2d8a5b",
    okTint: "rgba(45, 138, 91, 0.12)",
    markPlate: "rgba(14, 17, 19, 0.08)",
    markInk: "#0e1113",
    track: "#eae8df",
  },
  dark: {
    canvas: "#101216",
    stage: "#1b1e23",
    sunken: "#15181d",
    hairline: "rgba(255, 255, 255, 0.10)",
    ink: "#f5f4ee",
    secondary: "#d6d7d2",
    mist: "#9aa0a6",
    faint: "#6e747c",
    accent: "#adb49c",
    accentTint: "rgba(173, 180, 156, 0.16)",
    ok: "#7ec89b",
    okTint: "rgba(126, 200, 155, 0.14)",
    markPlate: "rgba(255, 255, 255, 0.10)",
    markInk: "#f5f4ee",
    track: "#252932",
  },
};

const SANS = '-apple-system, BlinkMacSystemFont, "SF Pro Text", "Inclusive Sans", sans-serif';
const MONO = '"JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, monospace';

function esc(s) {
  return String(s || "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

function fmtRate(v) {
  if (!v || !Number.isFinite(v)) return "--";
  return v >= 1000 ? Math.round(v).toLocaleString("en-US") : v.toFixed(1);
}

function fmtMs(ms) {
  if (!ms || !Number.isFinite(ms)) return "--";
  return ms >= 1000 ? `${(ms / 1000).toFixed(2)}s` : `${Math.round(ms)}ms`;
}

function fmtBytes(bytes) {
  if (!bytes || !Number.isFinite(bytes)) return "--";
  const gb = bytes / (1024 * 1024 * 1024);
  if (gb >= 1) return `${gb.toFixed(1)} GB`;
  return `${Math.round(bytes / (1024 * 1024))} MB`;
}

function roundRect(ctx, x, y, w, h, r) {
  const rad = Math.min(r, w / 2, h / 2);
  ctx.beginPath();
  ctx.moveTo(x + rad, y);
  ctx.arcTo(x + w, y, x + w, y + h, rad);
  ctx.arcTo(x + w, y + h, x, y + h, rad);
  ctx.arcTo(x, y + h, x, y, rad);
  ctx.arcTo(x, y, x + w, y, rad);
  ctx.closePath();
}

function drawMark(ctx, x, y, size, pal) {
  const sx = size / 40;
  const sy = (size * 0.95) / 38;
  ctx.save();
  ctx.translate(x, y);
  ctx.scale(sx, sy);
  roundRect(ctx, 0, 0, 40, 38, 9);
  ctx.fillStyle = pal.markPlate;
  ctx.fill();
  ctx.fillStyle = pal.markInk;
  const rects = [
    [17.9, 7.5, 4.2, 23.0],
    [22.1, 16.72, 4.2, 4.43],
    [13.7, 16.72, 4.2, 4.43],
    [26.3, 12.43, 4.2, 4.42],
    [9.5, 12.43, 4.2, 4.42],
    [26.3, 21.15, 4.2, 4.42],
    [9.5, 21.15, 4.2, 4.42],
  ];
  for (const [rx, ry, rw, rh] of rects) ctx.fillRect(rx, ry, rw, rh);
  ctx.restore();
}

function drawPill(ctx, x, y, text, opts) {
  const { font = `500 12.5px ${MONO}`, fg, bg, stroke, padX = 11, height = 26, dot = null } = opts;
  ctx.save();
  ctx.font = font;
  const tw = ctx.measureText(text).width;
  const dotW = dot ? 12 : 0;
  const w = Math.ceil(tw + padX * 2 + dotW);
  roundRect(ctx, x, y, w, height, height / 2);
  ctx.fillStyle = bg;
  ctx.fill();
  if (stroke) {
    ctx.strokeStyle = stroke;
    ctx.lineWidth = 1;
    ctx.stroke();
  }
  let tx = x + padX;
  if (dot) {
    ctx.beginPath();
    ctx.arc(tx + 3.5, y + height / 2, 3.5, 0, Math.PI * 2);
    ctx.fillStyle = dot;
    ctx.fill();
    tx += dotW;
  }
  ctx.fillStyle = fg;
  ctx.textBaseline = "middle";
  ctx.fillText(text, tx, y + height / 2 + 0.5);
  ctx.restore();
  return w;
}

function formatSampleLines(ctx, text, maxW, bodySize, pal) {
  const rawLines = String(text || "").replace(/\r\n?/g, "\n").split("\n");
  const out = [];
  let inCode = false;

  const pushWrapped = (str, opts) => {
    ctx.font = opts.font;
    const indentMatch = str.match(/^(\s*)/);
    const leading = indentMatch ? indentMatch[1] : "";
    const body = str.slice(leading.length);
    if (!body) {
      out.push({ text: "", ...opts });
      return;
    }
    const leadW = ctx.measureText(leading).width;
    const avail = Math.max(40, maxW - leadW - (opts.inCode ? 16 : 0));
    if (ctx.measureText(body).width <= avail) {
      out.push({ text: leading + body, ...opts });
      return;
    }
    const words = body.split(" ");
    let cur = "";
    let prefix = leading;
    const contLead = opts.inCode ? leading + "  " : leading;
    for (const w of words) {
      const cand = cur ? `${cur} ${w}` : w;
      if (ctx.measureText(cand).width <= avail) {
        cur = cand;
      } else {
        if (cur) {
          out.push({ text: prefix + cur, ...opts });
          prefix = contLead;
        }
        cur = w;
      }
    }
    if (cur) out.push({ text: prefix + cur, ...opts });
  };

  const monoFont = `400 ${bodySize}px ${MONO}`;
  const sansFont = `400 ${bodySize}px ${SANS}`;
  const boldFont = `600 ${bodySize + 0.5}px ${SANS}`;
  const headFont = `600 ${bodySize + 2}px ${SANS}`;
  const langFont = `500 ${Math.max(10, bodySize - 2)}px ${MONO}`;

  for (const raw of rawLines) {
    const trimmed = raw.trim();
    if (trimmed.startsWith("```") || trimmed.startsWith("~~~")) {
      if (!inCode) {
        inCode = true;
        const lang = trimmed.slice(3).trim();
        if (lang) out.push({ text: lang, font: langFont, color: pal.faint, inCode: true, isLang: true });
      } else {
        inCode = false;
        out.push({ text: "", font: sansFont, color: pal.secondary, inCode: false, spacer: true });
      }
      continue;
    }
    if (inCode) {
      const isComment = trimmed.startsWith("//") || trimmed.startsWith("# ");
      pushWrapped(raw, { font: monoFont, color: isComment ? pal.faint : pal.ink, inCode: true });
      continue;
    }
    if (!trimmed) {
      out.push({ text: "", font: sansFont, color: pal.secondary, inCode: false, spacer: true });
      continue;
    }
    const hMatch = trimmed.match(/^#{1,4}\s+(.*)$/);
    if (hMatch) {
      pushWrapped(hMatch[1].replace(/\*\*/g, ""), { font: headFont, color: pal.ink, inCode: false });
      continue;
    }
    if (trimmed.startsWith("- ") || trimmed.startsWith("* ")) {
      pushWrapped("• " + trimmed.slice(2).replace(/\*\*/g, ""), { font: sansFont, color: pal.secondary, inCode: false });
      continue;
    }
    const looksLikeCode = /^(func |let |var |import |struct |class |enum |return |for |if |guard |def |const |async |\}|\{)/.test(trimmed) || /^ {2,}\S/.test(raw);
    if (looksLikeCode) {
      const isComment = trimmed.startsWith("//");
      pushWrapped(raw, { font: monoFont, color: isComment ? pal.faint : pal.ink, inCode: true });
    } else {
      const clean = raw.replace(/\*\*(.*?)\*\*/g, "$1").replace(/`([^`]+)`/g, "$1");
      pushWrapped(clean, { font: raw.includes("**") ? boldFont : sansFont, color: pal.secondary, inCode: false });
    }
  }
  return out;
}

/** Streams one prompt against a Desert Ant model on this server (assumes already warmed). */
async function streamSinglePrompt({ target, presetID, prompt, maxTokens, signal, onUpdate }) {
  const started = performance.now();
  const payload = {
    model: target.modelID,
    messages: [{ role: "user", content: prompt }],
    max_tokens: maxTokens,
    temperature: 0,
    seed: 42,
    stream: true,
    stream_options: { include_usage: true },
  };

  const res = await fetch("/v1/chat/completions", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
    signal,
  });

  if (!res.ok) {
    let msg = `HTTP ${res.status}`;
    try {
      const err = await res.json();
      msg = err?.error?.message || msg;
    } catch {}
    throw new Error(msg);
  }

  const reader = res.body.getReader();
  const dec = new TextDecoder();
  let buf = "";
  let rawContent = "";
  let reasoningText = "";
  let text = "";
  let firstTokenAt = null;
  let chunks = [];
  let chunkCount = 0;
  let serverTimings = null;
  let serverUsage = null;

  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    buf += dec.decode(value, { stream: true });
    let nl;
    while ((nl = buf.indexOf("\n")) !== -1) {
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (!line.startsWith("data:")) continue;
      const raw = line.slice(5).trim();
      if (!raw || raw === "[DONE]") continue;
      let ev;
      try { ev = JSON.parse(raw); } catch { continue; }
      if (ev.error?.message) throw new Error(ev.error.message);
      const deltaObj = ev.choices?.[0]?.delta || ev.choices?.[0]?.message;
      const reasoningDelta = typeof deltaObj?.reasoning_content === "string" ? deltaObj.reasoning_content : "";
      const contentDelta = typeof deltaObj?.content === "string" ? deltaObj.content : "";
      if (reasoningDelta.length > 0 || contentDelta.length > 0) {
        const now = performance.now();
        if (firstTokenAt === null) firstTokenAt = now;
        if (reasoningDelta.length > 0) reasoningText += reasoningDelta;
        if (contentDelta.length > 0) rawContent += contentDelta;
        const parsed = splitReasoning(rawContent);
        text = parsed.answer;
        const hasThinking = reasoningText.length > 0 || parsed.thinking.length > 0;
        const totalChars = reasoningText.length + rawContent.length;
        chunkCount += 1;
        const estTok = Math.max(chunkCount, Math.round(totalChars / 4));
        chunks.push({
          t: Math.max(0, now - started),
          text,
          estTok,
          thinking: hasThinking && !text,
        });
        const decodeSec = Math.max(0.001, (now - firstTokenAt) / 1000);
        onUpdate?.({
          text,
          elapsedMs: now - started,
          ttftMs: firstTokenAt - started,
          liveTokPerSec: estTok / decodeSec,
          tokens: estTok,
        });
      }
      if (ev.timings) serverTimings = ev.timings;
      if (ev.usage) serverUsage = ev.usage;
    }
  }

  const finished = performance.now();
  const totalMs = Math.max(1, finished - started);
  const ttftMs = serverTimings?.ttft_ms ?? (firstTokenAt ? firstTokenAt - started : totalMs);
  const totalChars = reasoningText.length + rawContent.length;
  const totalEstTok = Math.max(chunkCount, Math.round(totalChars / 4));
  const tokens = serverUsage?.completion_tokens || totalEstTok;
  const decodeSec = Math.max(0.001, ((firstTokenAt ? finished - firstTokenAt : totalMs)) / 1000);
  const tokPerSec = serverTimings?.tok_per_sec || (tokens / decodeSec);
  const ppTokPerSec = serverTimings?.prompt_tok_per_sec || null;
  const dirtyMemoryBytes = serverTimings?.dirty_memory_bytes || null;

  return {
    target,
    presetID,
    prompt,
    text,
    chunks,
    totalEstTok,
    tokPerSec,
    ppTokPerSec,
    ttftMs,
    tokens,
    dirtyMemoryBytes,
    totalMs,
  };
}

/** Streams one benchmark run (single prompt or multi-prompt suite) against a Desert Ant model. */
async function streamBenchmarkLane({ target, preset, signal, onUpdate }) {
  // Warm up first: picking a model that is not loaded makes the server hot-swap it, and the
  // first request after a swap pays one-time load and kernel setup cost. Without this the
  // card reports a cold first token as if it were the steady state.
  await fetch("/v1/chat/completions", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      model: target.modelID,
      messages: [{ role: "user", content: "Hi" }],
      max_tokens: 1,
      temperature: 0,
      stream: false,
    }),
    signal,
  }).then((r) => r.text()).catch((err) => {
    if (err?.name === "AbortError") throw err;
  });

  if (!Array.isArray(preset.prompts) || !preset.prompts.length) {
    return streamSinglePrompt({
      target,
      presetID: preset.id,
      prompt: preset.prompt,
      maxTokens: preset.maxTokens,
      signal,
      onUpdate,
    });
  }

  const runs = [];
  for (let i = 0; i < preset.prompts.length; i++) {
    const item = preset.prompts[i];
    const r = await streamSinglePrompt({
      target,
      presetID: preset.id,
      prompt: item.prompt,
      maxTokens: preset.maxTokens,
      signal,
      onUpdate: (u) => {
        onUpdate?.({
          ...u,
          stepLabel: `${i + 1}/${preset.prompts.length} ${item.name}`,
        });
      },
    });
    runs.push(r);
  }

  const mean = (arr) => arr.reduce((a, b) => a + b, 0) / Math.max(1, arr.length);
  const ppVals = runs.map((r) => r.ppTokPerSec).filter((v) => v && Number.isFinite(v));
  const memVals = runs.map((r) => r.dirtyMemoryBytes).filter((v) => v && Number.isFinite(v));
  return {
    target,
    presetID: preset.id,
    prompt: preset.prompts[0].prompt,
    text: runs[0].text,
    chunks: runs[0].chunks,
    totalEstTok: runs.reduce((a, r) => a + r.totalEstTok, 0),
    tokPerSec: mean(runs.map((r) => r.tokPerSec)),
    ppTokPerSec: ppVals.length ? mean(ppVals) : null,
    ttftMs: mean(runs.map((r) => r.ttftMs)),
    tokens: runs.reduce((a, r) => a + r.tokens, 0),
    dirtyMemoryBytes: memVals.length ? Math.max(...memVals) : null,
    totalMs: runs.reduce((a, r) => a + r.totalMs, 0),
  };
}

/** Splits a hardware summary like "Apple M4 Max · 64GB · Metal" into chip, memory, and backend. */
function parseHardwareParts(hardwareStr) {
  const parts = String(hardwareStr || "On-device")
    .split("·")
    .map((s) => s.trim())
    .filter(Boolean);
  const chip = parts[0] || "On-device";
  const memory = parts.find((p) => /gb|mb|unified|ram|vram/i.test(p)) || parts[1] || "Local memory";
  const backend = parts.find((p) => /metal|cuda|vulkan|cpu|mlx|ane/i.test(p)) || parts[2] || "Native GPU";
  return { chip, memory, backend };
}

/** Draws the single-model Benchmark Card onto a canvas. Keep the layout in step with LLMBenchShare.swift. */
export function renderScorecardCanvas(canvas, data, options = {}) {
  const fmt = CARD_FORMATS[options.format] || CARD_FORMATS.card;
  const theme = options.theme === "dark" ? "dark" : "light";
  const pal = PALETTES[theme];
  const dpr = options.dpr || 2;
  const W = fmt.width;
  const H = fmt.height;
  const isTall = fmt.id === "vertical" || fmt.id === "square";
  const isVertical = fmt.id === "vertical";

  const results = Array.isArray(data.results) ? data.results : [];
  const idx = Math.max(0, Math.min(results.length - 1, Number(data.activeIndex) || 0));
  const r = data.result || results[idx] || null;

  canvas.width = Math.round(W * dpr);
  canvas.height = Math.round(H * dpr);

  const ctx = canvas.getContext("2d");
  ctx.save();
  ctx.scale(dpr, dpr);

  ctx.fillStyle = pal.canvas;
  ctx.fillRect(0, 0, W, H);

  const pad = isVertical ? 56 : 48;
  let y = isVertical ? 54 : 44;

  // 1. Brand lockup and hardware pill
  const markSize = isVertical ? 38 : 32;
  drawMark(ctx, pad, y, markSize, pal);
  ctx.fillStyle = pal.ink;
  ctx.font = `600 ${isVertical ? 24 : 20}px ${SANS}`;
  ctx.textBaseline = "middle";
  ctx.fillText("Desert Ant Labs", pad + markSize + 12, y + markSize * 0.48);

  const pillH = isVertical ? 34 : 30;
  const pillFont = `500 ${isVertical ? 13.5 : 12.5}px ${MONO}`;
  ctx.font = pillFont;
  const hwLabel = data.hardware || "On-device";
  const hwW = Math.ceil(ctx.measureText(hwLabel).width + 26);
  drawPill(ctx, W - pad - hwW, y + 1, hwLabel, {
    font: pillFont,
    fg: pal.ink,
    bg: pal.sunken,
    stroke: pal.hairline,
    height: pillH,
    padX: 13,
  });

  if (!r) {
    ctx.fillStyle = pal.faint;
    ctx.font = `400 17px ${SANS}`;
    ctx.textBaseline = "middle";
    ctx.fillText("Run a benchmark to generate this model's card.", pad, H / 2);
    ctx.restore();
    return;
  }

  y += markSize + (isVertical ? 42 : 30);

  // 2. Model name, edition badge, and subtitle
  const displayName = r.target.displayName || r.target.modelID;
  const rawEdition = r.target.edition || "Local";
  const isSilver = /silver/i.test(rawEdition);
  const edition = /^desert ant silver$/i.test(rawEdition)
    ? "Silver"
    : (/^desert ant$/i.test(rawEdition) ? "Standard" : rawEdition);
  const titleSize = isVertical ? 48 : 42;
  ctx.fillStyle = pal.ink;
  ctx.font = `700 ${titleSize}px ${SANS}`;
  ctx.textBaseline = "alphabetic";
  const titleBaseline = y + titleSize * 0.84;
  ctx.fillText(displayName, pad, titleBaseline);
  const titleW = ctx.measureText(displayName).width;

  const badgeH = isVertical ? 32 : 28;
  drawPill(ctx, Math.min(W - pad - 110, pad + titleW + 16), titleBaseline - badgeH + 4, edition, {
    font: `600 ${isVertical ? 14 : 13}px ${SANS}`,
    fg: isSilver ? pal.accent : pal.mist,
    bg: isSilver ? pal.accentTint : pal.sunken,
    stroke: isSilver ? pal.accent : pal.hairline,
    height: badgeH,
    padX: 12,
  });

  y = titleBaseline + (isVertical ? 28 : 24);
  const editionFull = isSilver ? "Desert Ant Silver" : edition;
  const subtitle = `On-device inference · ${editionFull} · ${data.presetLabel || "Standardized prompt"} · ${r.tokens || 0} decode tokens`;
  ctx.fillStyle = pal.mist;
  ctx.font = `400 ${isVertical ? 17 : 15}px ${SANS}`;
  ctx.fillText(subtitle, pad, y);

  y += isVertical ? 36 : 26;
  const innerW = W - pad * 2;
  const hw = parseHardwareParts(hwLabel);

  // 3. Metrics: 4 columns on wide cards, a 2x2 grid on square and vertical cards
  const metrics = [
    {
      label: "WRITE SPEED",
      value: fmtRate(r.tokPerSec),
      unit: "tok/s",
      sub: "Uncontended B=1 decode",
      accent: true,
    },
    {
      label: "PROMPT READ",
      value: r.ppTokPerSec ? fmtRate(r.ppTokPerSec) : "--",
      unit: r.ppTokPerSec ? "tok/s" : "",
      sub: "Prefill throughput",
      accent: false,
    },
    {
      label: "FIRST TOKEN",
      value: fmtMs(r.ttftMs),
      unit: "",
      sub: "Time to first token",
      accent: false,
    },
    {
      label: "DIRTY MEMORY",
      value: r.dirtyMemoryBytes ? fmtBytes(r.dirtyMemoryBytes) : "On-device",
      unit: "",
      sub: r.dirtyMemoryBytes ? "Resident dirty RAM" : "Unified memory",
      accent: false,
    },
  ];

  if (!isTall) {
    const stripH = fmt.id === "landscape" ? 164 : 148;
    roundRect(ctx, pad, y, innerW, stripH, 14);
    ctx.fillStyle = pal.stage;
    ctx.fill();
    ctx.strokeStyle = pal.hairline;
    ctx.lineWidth = 1.2;
    ctx.stroke();

    const colW = innerW / 4;
    for (let i = 1; i < 4; i++) {
      const dx = Math.round(pad + colW * i) + 0.5;
      ctx.beginPath();
      ctx.moveTo(dx, y + 22);
      ctx.lineTo(dx, y + stripH - 22);
      ctx.strokeStyle = pal.hairline;
      ctx.lineWidth = 1;
      ctx.stroke();
    }

    for (let i = 0; i < 4; i++) {
      const m = metrics[i];
      const cx = pad + colW * i + 26;
      ctx.fillStyle = pal.mist;
      ctx.font = `600 12px ${MONO}`;
      ctx.fillText(m.label, cx, y + 36);

      const numSize = m.accent ? 42 : 35;
      ctx.fillStyle = m.accent ? pal.accent : pal.ink;
      ctx.font = `700 ${numSize}px ${SANS}`;
      ctx.fillText(m.value, cx, y + 92);
      if (m.unit) {
        const vw = ctx.measureText(m.value).width;
        ctx.fillStyle = m.accent ? pal.accent : pal.mist;
        ctx.font = `500 ${m.accent ? 17 : 15}px ${SANS}`;
        ctx.fillText(" " + m.unit, cx + vw + 2, y + 92);
      }

      ctx.fillStyle = pal.mist;
      ctx.font = `400 13px ${SANS}`;
      ctx.fillText(m.sub, cx, y + 124);
    }
    y += stripH + (fmt.id === "landscape" ? 26 : 22);
  } else {
    const gap = 16;
    const cellW = (innerW - gap) / 2;
    const cellH = isVertical ? 168 : 144;
    for (let i = 0; i < 4; i++) {
      const m = metrics[i];
      const col = i % 2;
      const row = Math.floor(i / 2);
      const bx = pad + col * (cellW + gap);
      const by = y + row * (cellH + gap);
      roundRect(ctx, bx, by, cellW, cellH, 14);
      ctx.fillStyle = pal.stage;
      ctx.fill();
      ctx.strokeStyle = pal.hairline;
      ctx.lineWidth = 1.2;
      ctx.stroke();

      ctx.fillStyle = pal.mist;
      ctx.font = `600 ${isVertical ? 13 : 12}px ${MONO}`;
      ctx.fillText(m.label, bx + 26, by + 36);

      const numSize = m.accent ? (isVertical ? 48 : 40) : (isVertical ? 42 : 36);
      ctx.fillStyle = m.accent ? pal.accent : pal.ink;
      ctx.font = `700 ${numSize}px ${SANS}`;
      ctx.fillText(m.value, bx + 26, by + (isVertical ? 98 : 88));
      if (m.unit) {
        const vw = ctx.measureText(m.value).width;
        ctx.fillStyle = m.accent ? pal.accent : pal.mist;
        ctx.font = `500 17px ${SANS}`;
        ctx.fillText(" " + m.unit, bx + 28 + vw, by + (isVertical ? 98 : 88));
      }

      ctx.fillStyle = pal.mist;
      ctx.font = `400 ${isVertical ? 14 : 13}px ${SANS}`;
      ctx.fillText(m.sub, bx + 26, by + (isVertical ? 134 : 120));
    }
    y += cellH * 2 + gap + (isVertical ? 28 : 22);
  }

  // 4. System and run specs
  const specs = [
    { label: "SYSTEM", primary: hw.chip, secondary: hw.memory },
    { label: "RUNTIME", primary: `${hw.backend} · Ant Kernels`, secondary: "Memory-mapped .antk" },
    { label: "EDITION", primary: editionFull, secondary: "Uncontended single-stream" },
    { label: "WORKLOAD", primary: data.presetLabel || "pp512 / tg128", secondary: `${(r.totalMs / 1000).toFixed(2)}s · temp 0 · seed 42` },
  ];

  const specH = !isTall ? (fmt.id === "landscape" ? 162 : 146) : (isVertical ? 250 : 196);
  roundRect(ctx, pad, y, innerW, specH, 12);
  ctx.fillStyle = pal.sunken;
  ctx.fill();
  ctx.strokeStyle = pal.hairline;
  ctx.lineWidth = 1;
  ctx.stroke();

  if (!isTall) {
    const sColW = innerW / 4;
    for (let i = 1; i < 4; i++) {
      const dx = Math.round(pad + sColW * i) + 0.5;
      ctx.beginPath();
      ctx.moveTo(dx, y + 18);
      ctx.lineTo(dx, y + 88);
      ctx.strokeStyle = pal.hairline;
      ctx.lineWidth = 1;
      ctx.stroke();
    }
    for (let i = 0; i < 4; i++) {
      const s = specs[i];
      const sx = pad + sColW * i + 26;
      ctx.fillStyle = pal.mist;
      ctx.font = `600 11px ${MONO}`;
      ctx.fillText(s.label, sx, y + 32);
      ctx.fillStyle = pal.ink;
      ctx.font = `600 15.5px ${SANS}`;
      ctx.fillText(s.primary, sx, y + 58);
      ctx.fillStyle = pal.mist;
      ctx.font = `400 12.5px ${SANS}`;
      ctx.fillText(s.secondary, sx, y + 80);
    }
    const divY = y + specH - 44;
    ctx.beginPath();
    ctx.moveTo(pad + 26, divY);
    ctx.lineTo(pad + innerW - 26, divY);
    ctx.strokeStyle = pal.hairline;
    ctx.lineWidth = 1;
    ctx.stroke();

    ctx.fillStyle = pal.mist;
    ctx.font = `500 12.5px ${MONO}`;
    ctx.fillText(versionLine(), pad + 26, divY + 26);
    const rightMeta = "100% local · zero network";
    const rw = ctx.measureText(rightMeta).width;
    ctx.fillText(rightMeta, pad + innerW - 26 - rw, divY + 26);
    y += specH;
  } else {
    const sColW = innerW / 2;
    const rowH = isVertical ? 94 : 74;
    for (let i = 0; i < 4; i++) {
      const s = specs[i];
      const col = i % 2;
      const row = Math.floor(i / 2);
      const sx = pad + col * sColW + 26;
      const sy = y + row * rowH;
      ctx.fillStyle = pal.mist;
      ctx.font = `600 11.5px ${MONO}`;
      ctx.fillText(s.label, sx, sy + 30);
      ctx.fillStyle = pal.ink;
      ctx.font = `600 ${isVertical ? 17 : 15}px ${SANS}`;
      ctx.fillText(s.primary, sx, sy + 54);
      ctx.fillStyle = pal.mist;
      ctx.font = `400 13px ${SANS}`;
      ctx.fillText(s.secondary, sx, sy + 74);
    }
    const divY = y + specH - 44;
    ctx.beginPath();
    ctx.moveTo(pad + 26, divY);
    ctx.lineTo(pad + innerW - 26, divY);
    ctx.strokeStyle = pal.hairline;
    ctx.lineWidth = 1;
    ctx.stroke();
    ctx.fillStyle = pal.mist;
    ctx.font = `500 12.5px ${MONO}`;
    ctx.fillText(versionLine(), pad + 26, divY + 26);
    const rightMeta = "100% local · zero network";
    ctx.fillText(rightMeta, pad + innerW - 26 - ctx.measureText(rightMeta).width, divY + 26);
    y += specH + (isVertical ? 28 : 20);

    // Square and vertical cards fill the leftover height with a sample of the output.
    const footReserve = isVertical ? 96 : 74;
    const sampleH = H - y - footReserve;
    if (sampleH >= 130 && r.text) {
      roundRect(ctx, pad, y, innerW, sampleH, 14);
      ctx.fillStyle = pal.stage;
      ctx.fill();
      ctx.strokeStyle = pal.hairline;
      ctx.lineWidth = 1;
      ctx.stroke();

      ctx.fillStyle = pal.mist;
      ctx.font = `600 11.5px ${MONO}`;
      ctx.fillText("GENERATED SAMPLE", pad + 26, y + 32);

      const cleanSample = splitReasoning(String(r.text)).answer.trim();
      const bodySize = isVertical ? 15 : 13.5;
      const lineH = Math.round(bodySize * 1.55);
      const lines = formatSampleLines(ctx, cleanSample, innerW - 52, bodySize, pal);
      const maxLines = Math.max(2, Math.floor((sampleH - 60) / lineH));
      let ly = y + 58;
      for (const ln of lines.slice(0, maxLines)) {
        if (ln.spacer) {
          ly += Math.round(lineH * 0.45);
          continue;
        }
        ctx.font = ln.font;
        ctx.fillStyle = ln.color;
        ctx.fillText(ln.text, pad + 26, ly);
        ly += lineH;
        if (ly > y + sampleH - 18) break;
      }
    }
  }

  // 5. Footer
  const footY = H - (isVertical ? 42 : 30);
  ctx.fillStyle = pal.mist;
  ctx.font = `500 ${isVertical ? 17 : 15}px ${MONO}`;
  ctx.textBaseline = "alphabetic";
  ctx.fillText("desertant.com", pad, footY);

  const cmd = `da bench ${r.target.modelID} --share`;
  ctx.font = `500 ${isVertical ? 15 : 13.5}px ${MONO}`;
  const cw = ctx.measureText(cmd).width;
  ctx.fillStyle = pal.faint;
  ctx.fillText(cmd, W - pad - cw, footY);

  ctx.restore();
}

/** The CLI and SDK versions the server reports, printed on each card. */
let versionText = "Desert Ant CLI";
function versionLine() {
  return versionText;
}

/** Controller for the Benchmark view in index.html. */
export function createBenchmarkController({ boot, showToast, getTheme }) {
  if (boot.versions) versionText = boot.versions;
  const state = {
    open: false,
    presetID: BENCH_PRESETS[0].id,
    hardware: boot.hardware || "On-device",
    models: [],
    selectedModelIDs: new Set([boot.model]),
    results: [],            // Scorecard run results
    activeCardIndex: 0,     // Active single-model card index in the carousel
    exportFormat: "card",
    exportTheme: getTheme(),
    running: false,
    abortController: null,
  };

  const $ = (id) => document.getElementById(id);

  function currentPreset() {
    return BENCH_PRESETS.find((p) => p.id === state.presetID) || BENCH_PRESETS[0];
  }

  async function loadTargets() {
    try {
      const res = await fetch("/v1/benchmark/targets");
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const data = await res.json();
      state.hardware = data.hardware || state.hardware;
      state.models = Array.isArray(data.models) && data.models.length
        ? data.models
        : [{ id: boot.model, displayName: boot.displayName, edition: boot.edition, isActive: true }];
      if (state.selectedModelIDs.size === 0 && state.models.length) {
        state.selectedModelIDs.add(state.models[0].id);
      }
    } catch {
      if (!state.models.length) {
        state.models = [{ id: boot.model, displayName: boot.displayName, edition: boot.edition, isActive: true }];
      }
    }
    render();
  }

  function renderModelPicker() {
    const wrap = $("bench-models");
    if (!wrap) return;
    wrap.innerHTML = "";
    for (const m of state.models) {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "bench-chip";
      const active = state.selectedModelIDs.has(m.id);
      btn.setAttribute("aria-pressed", String(active));
      btn.innerHTML = `<span class="bench-chip-dot"></span><span>${esc(m.displayName || m.id)}</span>${m.edition ? `<span class="bench-chip-ed">${esc(m.edition)}</span>` : ""}`;
      btn.addEventListener("click", () => {
        if (state.selectedModelIDs.has(m.id)) {
          if (state.selectedModelIDs.size > 1) state.selectedModelIDs.delete(m.id);
        } else {
          state.selectedModelIDs.add(m.id);
        }
        renderModelPicker();
      });
      wrap.appendChild(btn);
    }
  }

  function renderResultsTable() {
    const body = $("bench-results-body");
    const hero = $("bench-hero");
    const exportSection = $("bench-scorecard-export");
    if (!body || !hero) return;

    if (!state.results.length) {
      hero.hidden = true;
      if (exportSection) exportSection.hidden = true;
      body.innerHTML = `<div class="bench-empty">Select one or more local models above and click <strong>Run Benchmark</strong> to measure tok/s, TTFT, and memory on this machine.</div>`;
      return;
    }

    const best = state.results.reduce((a, b) => (b.tokPerSec > a.tokPerSec ? b : a), state.results[0]);
    const fastestTTFT = state.results.reduce((a, b) => (b.ttftMs < a.ttftMs ? b : a), state.results[0]);
    const maxRate = Math.max(1, best.tokPerSec);

    hero.hidden = false;
    $("bench-kpi-speed").textContent = `${fmtRate(best.tokPerSec)} tok/s`;
    $("bench-kpi-ttft").textContent = fmtMs(fastestTTFT.ttftMs);
    $("bench-kpi-pp").textContent = best.ppTokPerSec ? `${fmtRate(best.ppTokPerSec)} tok/s` : "--";
    $("bench-kpi-mem").textContent = fmtBytes(best.dirtyMemoryBytes);

    body.innerHTML = "";
    const clampedIdx = Math.max(0, Math.min(state.results.length - 1, state.activeCardIndex));
    state.activeCardIndex = clampedIdx;

    state.results.forEach((r, idx) => {
      const pct = Math.max(4, Math.min(100, (r.tokPerSec / maxRate) * 100));
      const row = document.createElement("div");
      row.className = "bench-row" + (idx === state.activeCardIndex ? " is-selected" : "");
      row.title = "Click to view this model's Benchmark Card";
      row.innerHTML = `
        <div class="bench-row-head">
          <div class="bench-row-name">
            <strong>${esc(r.target.displayName || r.target.modelID)}</strong>
            ${r.target.edition ? `<span class="bench-chip-ed">${esc(r.target.edition)}</span>` : ""}
          </div>
          <div class="bench-row-stats">
            <span class="bench-stat-speed">${fmtRate(r.tokPerSec)} tok/s</span>
            <span>${fmtMs(r.ttftMs)} ttft</span>
            <span>${esc(r.tokens)} tok</span>
            ${r.dirtyMemoryBytes ? `<span>${fmtBytes(r.dirtyMemoryBytes)}</span>` : ""}
          </div>
        </div>
        <div class="bench-bar-track"><div class="bench-bar-fill" style="width:${pct.toFixed(1)}%"></div></div>
      `;
      row.addEventListener("click", () => selectCardIndex(idx));
      body.appendChild(row);
    });

    if (exportSection) {
      exportSection.hidden = false;
      renderCarouselControls();
      renderScorecardPreview();
    }
  }

  function selectCardIndex(nextIdx) {
    if (!state.results.length) return;
    const len = state.results.length;
    state.activeCardIndex = ((nextIdx % len) + len) % len;
    const body = $("bench-results-body");
    if (body) {
      [...body.querySelectorAll(".bench-row")].forEach((el, i) => {
        el.classList.toggle("is-selected", i === state.activeCardIndex);
      });
    }
    renderCarouselControls();
    renderScorecardPreview();
  }

  function renderCarouselControls() {
    const bar = $("bench-carousel-bar");
    const tabs = $("bench-card-tabs");
    const countBadge = $("bench-card-count");
    const dlAllBtn = $("bench-download-all-png");
    const prevBtn = $("bench-card-prev");
    const nextBtn = $("bench-card-next");
    if (prevBtn && !prevBtn.innerHTML) prevBtn.innerHTML = ICONS.chevronLeft;
    if (nextBtn && !nextBtn.innerHTML) nextBtn.innerHTML = ICONS.chevronRight;

    const total = state.results.length;
    const multi = total > 1;
    if (bar) bar.hidden = !multi;
    if (countBadge) {
      countBadge.hidden = !multi;
      if (multi) countBadge.textContent = `${state.activeCardIndex + 1} / ${total}`;
    }
    if (dlAllBtn) {
      dlAllBtn.hidden = !multi;
      if (multi) dlAllBtn.textContent = `Download All (${total})`;
    }
    if (!tabs || !multi) return;

    tabs.innerHTML = "";
    state.results.forEach((r, i) => {
      const tab = document.createElement("button");
      tab.type = "button";
      tab.role = "tab";
      tab.className = "bench-carousel-tab";
      const selected = i === state.activeCardIndex;
      tab.setAttribute("aria-selected", String(selected));
      const name = r.target.displayName || r.target.modelID;
      tab.innerHTML = `<span>${esc(name)}</span><span class="bench-carousel-tab-rate">${fmtRate(r.tokPerSec)}</span>`;
      tab.addEventListener("click", () => selectCardIndex(i));
      tabs.appendChild(tab);
      if (selected) {
        tab.scrollIntoView({ block: "nearest", inline: "nearest" });
      }
    });
  }

  function renderScorecardPreview() {
    const canvas = $("bench-scorecard-canvas");
    if (!canvas) return;
    renderScorecardCanvas(canvas, {
      hardware: state.hardware,
      presetLabel: currentPreset().label,
      results: state.results,
      activeIndex: state.activeCardIndex,
    }, { format: state.exportFormat, theme: state.exportTheme, dpr: 2 });
  }

  function render() {
    const hwEl = $("bench-hw");
    if (hwEl) hwEl.textContent = state.hardware;

    document.querySelectorAll("[data-bench-preset]").forEach((b) => {
      b.setAttribute("aria-pressed", String(b.dataset.benchPreset === state.presetID));
    });
    document.querySelectorAll("[data-bench-format]").forEach((b) => {
      b.setAttribute("aria-pressed", String(b.dataset.benchFormat === state.exportFormat));
    });
    document.querySelectorAll("[data-bench-theme]").forEach((b) => {
      b.setAttribute("aria-pressed", String(b.dataset.benchTheme === state.exportTheme));
    });

    const runBtn = $("bench-run-btn");
    if (runBtn) {
      runBtn.innerHTML = state.running
        ? `${ICONS.stop}<span>Stop</span>`
        : `${ICONS.play}<span>Run Benchmark</span>`;
    }

    const status = $("bench-live-status");
    if (status && !state.running && !state.results.length) {
      const p = currentPreset();
      status.textContent = `Ready · ${p.label} (${p.spec}) · temp 0 · seed 42`;
    }

    renderModelPicker();
    renderResultsTable();
  }

  async function runScorecard() {
    const preset = currentPreset();
    const chosen = state.models.filter((m) => state.selectedModelIDs.has(m.id));
    if (!chosen.length) return;
    state.running = true;
    state.abortController = new AbortController();
    state.results = [];
    state.activeCardIndex = 0;
    const status = $("bench-live-status");
    render();

    try {
      for (let i = 0; i < chosen.length; i++) {
        const m = chosen[i];
        const target = {
          kind: "desert-ant",
          modelID: m.id,
          displayName: m.displayName || m.id,
          edition: m.edition || "",
          baseURL: "",
        };
        if (status) status.textContent = `Running ${i + 1}/${chosen.length}: ${target.displayName}...`;
        const res = await streamBenchmarkLane({
          target,
          preset,
          signal: state.abortController.signal,
          onUpdate: (u) => {
            if (status) {
              const step = u.stepLabel ? ` · ${u.stepLabel}` : "";
              status.textContent = `${target.displayName}${step} · ${fmtRate(u.liveTokPerSec)} tok/s · ${fmtMs(u.ttftMs)} ttft · ${u.tokens} tok`;
            }
          },
        });
        state.results.push(res);
        state.activeCardIndex = state.results.length - 1;
        renderResultsTable();
      }
      state.activeCardIndex = 0;
      renderResultsTable();
      if (status) status.textContent = `Done · ${state.results.length} ${state.results.length === 1 ? "model" : "models"} measured on ${state.hardware}`;
    } catch (err) {
      if (err.name !== "AbortError") {
        if (status) status.textContent = `Error: ${err.message}`;
        showToast(`Benchmark failed: ${err.message}`);
      } else if (status) {
        status.textContent = "Benchmark stopped.";
      }
    } finally {
      state.running = false;
      state.abortController = null;
      render();
    }
  }

  function open() {
    state.exportTheme = getTheme();
    state.open = true;
    const view = $("benchmark-view");
    const chatStage = document.querySelector(".chat-stage");
    const composerWrap = document.querySelector(".chat-composer-wrap");
    if (view) view.hidden = false;
    if (chatStage) chatStage.hidden = true;
    if (composerWrap) composerWrap.hidden = true;
    $("bench-btn")?.setAttribute("aria-pressed", "true");
    loadTargets();
    render();
  }

  function close() {
    state.open = false;
    const view = $("benchmark-view");
    const chatStage = document.querySelector(".chat-stage");
    const composerWrap = document.querySelector(".chat-composer-wrap");
    if (view) view.hidden = true;
    if (chatStage) chatStage.hidden = false;
    if (composerWrap) composerWrap.hidden = false;
    $("bench-btn")?.setAttribute("aria-pressed", "false");
  }

  function toggle() {
    if (state.open) close();
    else open();
  }

  function bindEvents() {
    $("bench-back-btn")?.addEventListener("click", close);

    document.querySelectorAll("[data-bench-preset]").forEach((btn) => {
      btn.addEventListener("click", () => {
        if (state.running) return;
        state.presetID = btn.dataset.benchPreset;
        render();
      });
    });

    $("bench-select-all")?.addEventListener("click", () => {
      for (const m of state.models) state.selectedModelIDs.add(m.id);
      renderModelPicker();
    });

    $("bench-run-btn")?.addEventListener("click", () => {
      if (state.running) {
        state.abortController?.abort();
        return;
      }
      runScorecard();
    });

    document.querySelectorAll("[data-bench-format]").forEach((btn) => {
      btn.addEventListener("click", () => {
        state.exportFormat = btn.dataset.benchFormat;
        render();
      });
    });

    document.querySelectorAll("[data-bench-theme]").forEach((btn) => {
      btn.addEventListener("click", () => {
        state.exportTheme = btn.dataset.benchTheme;
        render();
      });
    });

    $("bench-card-prev")?.addEventListener("click", () => selectCardIndex(state.activeCardIndex - 1));
    $("bench-card-next")?.addEventListener("click", () => selectCardIndex(state.activeCardIndex + 1));

    $("bench-copy-png")?.addEventListener("click", async () => {
      const canvas = $("bench-scorecard-canvas");
      if (!canvas) return;
      try {
        if (navigator.clipboard?.write && window.ClipboardItem) {
          await navigator.clipboard.write([new ClipboardItem({ "image/png": canvasToPNGBlob(canvas) })]);
          const cur = state.results[state.activeCardIndex];
          showToast(`Copied ${cur?.target?.displayName || "Benchmark"} Card PNG`);
        } else if (!window.isSecureContext) {
          showToast("Image copy needs HTTPS on Tailscale (da serve --tailscale-https), or use Download PNG");
        } else {
          showToast("Clipboard image copy unsupported; use Download PNG");
        }
      } catch {
        showToast("Could not copy image; use Download PNG");
      }
    });

    $("bench-download-png")?.addEventListener("click", async () => {
      const canvas = $("bench-scorecard-canvas");
      if (!canvas) return;
      const cur = state.results[state.activeCardIndex];
      const opts = { hardware: state.hardware, format: state.exportFormat, theme: state.exportTheme };
      const base = buildScorecardBaseName(cur?.target, opts);
      const dupCount = state.results.filter((item) => buildScorecardBaseName(item?.target, opts) === base).length;
      const filename = dupCount > 1 ? `${base}-${state.activeCardIndex + 1}.png` : `${base}.png`;
      const blob = await canvasToPNGBlob(canvas);
      const a = document.createElement("a");
      a.href = URL.createObjectURL(blob);
      a.download = filename;
      document.body.appendChild(a);
      a.click();
      a.remove();
      setTimeout(() => URL.revokeObjectURL(a.href), 2000);
      showToast(`Saved ${cur?.target?.displayName || "Benchmark"} Card PNG`);
    });

    let exportingAll = false;
    $("bench-download-all-png")?.addEventListener("click", async () => {
      const canvas = $("bench-scorecard-canvas");
      const btn = $("bench-download-all-png");
      if (!canvas || state.results.length < 2 || exportingAll) return;
      exportingAll = true;
      if (btn) btn.disabled = true;
      const savedIdx = state.activeCardIndex;
      try {
        const opts = { hardware: state.hardware, format: state.exportFormat, theme: state.exportTheme };
        const bases = state.results.map((r) => buildScorecardBaseName(r?.target, opts));
        const baseCounts = new Map();
        for (const b of bases) baseCounts.set(b, (baseCounts.get(b) || 0) + 1);

        for (let i = 0; i < state.results.length; i++) {
          renderScorecardCanvas(canvas, {
            hardware: state.hardware,
            presetLabel: currentPreset().label,
            results: state.results,
            activeIndex: i,
          }, { format: state.exportFormat, theme: state.exportTheme, dpr: 2 });
          const blob = await canvasToPNGBlob(canvas);
          const base = bases[i];
          const filename = (baseCounts.get(base) || 0) > 1 ? `${base}-${i + 1}.png` : `${base}.png`;
          const a = document.createElement("a");
          a.href = URL.createObjectURL(blob);
          a.download = filename;
          document.body.appendChild(a);
          a.click();
          a.remove();
          await new Promise((res) => setTimeout(res, 140));
          setTimeout(() => URL.revokeObjectURL(a.href), 3000);
        }
        selectCardIndex(savedIdx);
        showToast(`Saved ${state.results.length} Benchmark Card PNGs`);
      } finally {
        exportingAll = false;
        if (btn) btn.disabled = false;
      }
    });

    document.addEventListener("keydown", (e) => {
      if (!state.open || document.querySelector("dialog[open]")) return;
      if (e.key === "Escape" && !state.running) {
        close();
      } else if (state.results.length > 1 && !document.activeElement?.matches?.("input, textarea, select")) {
        if (e.key === "ArrowLeft") {
          e.preventDefault();
          selectCardIndex(state.activeCardIndex - 1);
        } else if (e.key === "ArrowRight") {
          e.preventDefault();
          selectCardIndex(state.activeCardIndex + 1);
        }
      }
    });
  }

  bindEvents();

  return { open, close, toggle, isOpen: () => state.open, loadTargets };
}
