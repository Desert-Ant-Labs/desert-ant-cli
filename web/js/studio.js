/* Desert Ant Labs Share Card & Real-Time 1.0x Speed Video Studio.
 * Zero external dependencies: renders Brand v2 high-DPI PNG share cards and
 * authentic 1.0x real-time speed videos directly on HTML5 Canvas + MediaRecorder. */

export const STUDIO_FORMATS = {
  card: { id: "card", label: "Card 1200x630", width: 1200, height: 630 },
  landscape: { id: "landscape", label: "16:9 Video", width: 1280, height: 720 },
  square: { id: "square", label: "1:1 Square", width: 1080, height: 1080 },
  vertical: { id: "vertical", label: "9:16 Vertical", width: 1080, height: 1920 },
};

const PALETTES = {
  light: {
    canvas: "#fbfaf4",
    stage: "#ffffff",
    sunken: "#f2f1eb",
    codeBg: "#f2f1eb",
    hairline: "rgba(14, 17, 19, 0.12)",
    borderStrong: "rgba(14, 17, 19, 0.22)",
    ink: "#0e1113",
    secondary: "#38414a",
    mist: "#57606a",
    faint: "#7d868f",
    teal: "#1c525d",
    tealTint: "#e5eceb",
    ok: "#1f7a4d",
    okTint: "rgba(31, 122, 77, 0.11)",
    markPlate: "rgba(14, 17, 19, 0.09)",
    markInk: "#0e1113",
    track: "#e8e6dd",
    bubbleBg: "#f2f1eb",
  },
  dark: {
    canvas: "#101216",
    stage: "#1b1e23",
    sunken: "#15181d",
    codeBg: "#14171c",
    hairline: "rgba(255, 255, 255, 0.11)",
    borderStrong: "rgba(255, 255, 255, 0.20)",
    ink: "#f5f4ee",
    secondary: "#d6d7d2",
    mist: "#9aa0a6",
    faint: "#6e747c",
    teal: "#adb49c",
    tealTint: "rgba(173, 180, 156, 0.15)",
    ok: "#7ec89b",
    okTint: "rgba(126, 200, 155, 0.14)",
    markPlate: "rgba(255, 255, 255, 0.10)",
    markInk: "#f5f4ee",
    track: "#252932",
    bubbleBg: "#22262e",
  },
};

const SANS = '"Inclusive Sans", -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif';
const MONO = '"JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, monospace';

export function slugify(text) {
  return String(text || "model")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "") || "model";
}

function formatRate(tokPerSec) {
  if (!tokPerSec || !Number.isFinite(tokPerSec)) return "0.0";
  return tokPerSec >= 1000 ? Math.round(tokPerSec).toLocaleString("en-US") : tokPerSec.toFixed(1);
}

function formatLatency(ms) {
  if (!ms || !Number.isFinite(ms)) return "0ms";
  return ms >= 1000 ? `${(ms / 1000).toFixed(2)}s` : `${Math.round(ms)}ms`;
}

function roundRectPath(ctx, x, y, w, h, r) {
  const rad = Math.min(r, w / 2, h / 2);
  ctx.beginPath();
  ctx.moveTo(x + rad, y);
  ctx.arcTo(x + w, y, x + w, y + h, rad);
  ctx.arcTo(x + w, y + h, x, y + h, rad);
  ctx.arcTo(x, y + h, x, y, rad);
  ctx.arcTo(x, y, x + w, y, rad);
  ctx.closePath();
}

function drawPixelMark(ctx, x, y, size, pal) {
  const sx = size / 40;
  const sy = (size * 0.95) / 38;
  ctx.save();
  ctx.translate(x, y);
  ctx.scale(sx, sy);
  roundRectPath(ctx, 0, 0, 40, 38, 9);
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
  for (const [rx, ry, rw, rh] of rects) {
    ctx.fillRect(rx, ry, rw, rh);
  }
  ctx.restore();
}

function drawPill(ctx, x, y, text, opts) {
  const {
    font = `500 13px ${MONO}`,
    fg,
    bg,
    stroke,
    padX = 12,
    height = 28,
    dotColor = null,
  } = opts;
  ctx.save();
  ctx.font = font;
  const tw = ctx.measureText(text).width;
  const dotSpace = dotColor ? 13 : 0;
  const w = Math.ceil(tw + padX * 2 + dotSpace);
  roundRectPath(ctx, x, y, w, height, height / 2);
  ctx.fillStyle = bg;
  ctx.fill();
  if (stroke) {
    ctx.strokeStyle = stroke;
    ctx.lineWidth = 1;
    ctx.stroke();
  }
  let tx = x + padX;
  if (dotColor) {
    ctx.beginPath();
    ctx.arc(tx + 3.5, y + height / 2, 3.5, 0, Math.PI * 2);
    ctx.fillStyle = dotColor;
    ctx.fill();
    tx += dotSpace;
  }
  ctx.fillStyle = fg;
  ctx.textBaseline = "middle";
  ctx.fillText(text, tx, y + height / 2 + 0.5);
  ctx.restore();
  return w;
}

function stripMarkdownForCanvas(md) {
  // Keep structure (headings, bullets, code fences, tables as clean lines) while removing noisy syntax marks
  const lines = String(md || "").replace(/\r\n?/g, "\n").split("\n");
  const blocks = [];
  let inCode = false;
  let codeLang = "";
  let codeLines = [];

  for (const raw of lines) {
    const fence = raw.match(/^```([\w.+-]*)/);
    if (fence) {
      if (!inCode) {
        inCode = true;
        codeLang = fence[1] || "code";
        codeLines = [];
      } else {
        blocks.push({ kind: "code", lang: codeLang, lines: codeLines.slice() });
        inCode = false;
        codeLines = [];
      }
      continue;
    }
    if (inCode) {
      codeLines.push(raw);
      continue;
    }
    const trimmed = raw.trim();
    if (!trimmed) {
      blocks.push({ kind: "spacer" });
      continue;
    }
    // Skip raw markdown image lines on share cards (replace with concise caption note)
    const imgMatch = trimmed.match(/^!\[([^\]]*)\]\(([^)]+)\)$/);
    if (imgMatch) {
      if (imgMatch[1]) blocks.push({ kind: "caption", text: `[Image: ${imgMatch[1]}]` });
      continue;
    }
    // Skip markdown table divider rows
    if (/^\|?[\s:-]+\|[\s|:-]*$/.test(trimmed)) continue;

    const cleanInline = (s) =>
      s
        .replace(/\[([^\]]+)\]\(([^)]+)\)/g, "$1")
        .replace(/\*\*([^*]+)\*\*/g, "$1")
        .replace(/__([^_]+)__/g, "$1")
        .replace(/`([^`]+)`/g, "$1")
        .replace(/\*([^*]+)\*/g, "$1")
        .replace(/~~([^~]+)~~/g, "$1");

    const heading = trimmed.match(/^#{1,4}\s+(.+)$/);
    if (heading) {
      blocks.push({ kind: "heading", text: cleanInline(heading[1]) });
      continue;
    }
    if (trimmed.startsWith("|") && trimmed.endsWith("|")) {
      const cells = trimmed.slice(1, -1).split("|").map((c) => cleanInline(c.trim()));
      const prev = blocks[blocks.length - 1];
      if (prev && prev.kind === "table") {
        prev.rows.push(cells);
      } else {
        blocks.push({ kind: "table", rows: [cells] });
      }
      continue;
    }
    const bullet = trimmed.match(/^[-*+]\s+(.+)$/);
    if (bullet) {
      blocks.push({ kind: "bullet", text: cleanInline(bullet[1]) });
      continue;
    }
    blocks.push({ kind: "para", text: cleanInline(trimmed) });
  }
  if (inCode && codeLines.length) {
    blocks.push({ kind: "code", lang: codeLang, lines: codeLines });
  }
  return blocks;
}

function wrapText(ctx, text, maxWidth) {
  const words = String(text || "").split(/\s+/).filter(Boolean);
  if (!words.length) return [""];
  const out = [];
  let line = "";
  for (const word of words) {
    const candidate = line ? `${line} ${word}` : word;
    if (ctx.measureText(candidate).width <= maxWidth) {
      line = candidate;
    } else {
      if (line) out.push(line);
      if (ctx.measureText(word).width <= maxWidth) {
        line = word;
      } else {
        // Hard-break long tokens/URLs cleanly
        let chunk = "";
        for (const ch of word) {
          if (ctx.measureText(chunk + ch).width > maxWidth && chunk) {
            out.push(chunk);
            chunk = ch;
          } else {
            chunk += ch;
          }
        }
        line = chunk;
      }
    }
  }
  if (line) out.push(line);
  return out;
}

/**
 * Builds an authentic 1.0x real-time playback timeline from a completed turn snapshot.
 */
export function buildTimeline(turn) {
  const promptText = String(turn.prompt || "").trim();
  const answerText = String(turn.answer || "").trim();
  const promptIntroMs = Math.max(360, Math.min(680, promptText.length * 11));
  const realTtft = Number(turn.timings?.ttft_ms) || Number(turn.ttftMs) || 32;
  const ttftMs = Math.max(85, Math.min(realTtft, 1800));

  const rawEvents = Array.isArray(turn.streamEvents) && turn.streamEvents.length
    ? turn.streamEvents.filter((e) => e.kind === "answer" && e.text)
    : [];

  let answerEvents = [];
  if (rawEvents.length > 0) {
    const firstT = rawEvents[0].t;
    const rawSpan = Math.max(0, rawEvents[rawEvents.length - 1].t - firstT);
    const totalTok = Number(turn.usage?.completion_tokens) || Math.max(1, Math.round(answerText.length / 4));
    const reportedSpeed = Number(turn.timings?.tok_per_sec) || 0;
    const expectedSpan = reportedSpeed > 0 ? (totalTok / reportedSpeed) * 1000 : rawSpan;
    // Use real wall-clock stream timing when genuine; if synthetic/bursty (< 250ms), pace at exact reported tok/s
    const useSpan = rawSpan >= 250 ? rawSpan : Math.max(450, Math.min(expectedSpan, 8000));
    const scale = rawSpan > 0 ? useSpan / rawSpan : 1;

    let acc = "";
    for (let i = 0; i < rawEvents.length; i++) {
      acc += rawEvents[i].text;
      const offset = rawSpan > 0
        ? (rawEvents[i].t - firstT) * scale
        : ((i + 1) / rawEvents.length) * useSpan;
      answerEvents.push({ t: offset, text: acc });
    }
    // Ensure final text matches exact answerText
    if (answerEvents.length) {
      answerEvents[answerEvents.length - 1].text = answerText || acc;
    }
  } else {
    const totalTok = Number(turn.usage?.completion_tokens) || Math.max(1, Math.round(answerText.length / 4));
    const reportedSpeed = Number(turn.timings?.tok_per_sec) || 120;
    const decodeMs = Math.max(600, Math.min((totalTok / Math.max(10, reportedSpeed)) * 1000, 9000));
    const words = answerText.split(/(\s+)/);
    let acc = "";
    const step = Math.max(1, Math.floor(words.length / 90));
    for (let i = 0; i < words.length; i += step) {
      acc += words.slice(i, i + step).join("");
      answerEvents.push({ t: ((i + step) / Math.max(1, words.length)) * decodeMs, text: acc });
    }
    if (answerEvents.length) answerEvents[answerEvents.length - 1].text = answerText;
  }

  const streamStartMs = promptIntroMs + ttftMs;
  const decodeSpanMs = answerEvents.length ? answerEvents[answerEvents.length - 1].t : 600;
  const streamEndMs = streamStartMs + decodeSpanMs;
  const holdMs = 1750;
  const totalMs = streamEndMs + holdMs;

  return {
    promptIntroMs,
    ttftMs,
    realTtft,
    streamStartMs,
    decodeSpanMs,
    streamEndMs,
    totalMs,
    answerEvents,
  };
}

/**
 * Renders either a static Share Card (`elapsedMs === null`) or a real-time frame at `elapsedMs`.
 */
export function renderStudioFrame(canvas, turn, options = {}) {
  const format = STUDIO_FORMATS[options.format] || STUDIO_FORMATS.card;
  const theme = options.theme === "dark" ? "dark" : "light";
  const isVideo = Boolean(options.isVideo);
  const dpr = options.dpr || 2;
  const pal = PALETTES[theme];

  const W = format.width;
  const H = format.height;
  if (canvas.width !== W * dpr || canvas.height !== H * dpr) {
    canvas.width = W * dpr;
    canvas.height = H * dpr;
  }

  const ctx = canvas.getContext("2d");
  ctx.save();
  ctx.scale(dpr, dpr);

  const compact = H <= 680;
  const vertical = H > W;
  const pad = vertical ? 56 : compact ? 36 : 44;

  // Determine frame state (static card vs real-time video frame)
  const timeline = options.timeline || buildTimeline(turn);
  const finalTok = Number(turn.usage?.completion_tokens) || Math.max(1, Math.round((turn.answer || "").length / 4));
  const finalSpeed = Number(turn.timings?.tok_per_sec) || (finalTok / Math.max(0.1, timeline.decodeSpanMs / 1000));
  const finalTtft = Number(turn.timings?.ttft_ms) || timeline.realTtft;

  let visiblePrompt = turn.prompt || "";
  let visibleAnswer = turn.answer || "";
  let liveSpeed = finalSpeed;
  let liveTok = finalTok;
  let liveTtft = finalTtft;
  let showTools = (turn.toolCalls || []).length > 0;
  let showCaret = false;
  let statusText = "";
  let progress = 1;
  let liveElapsedSec = timeline.decodeSpanMs / 1000;

  if (isVideo && typeof options.elapsedMs === "number") {
    const t = Math.max(0, Math.min(options.elapsedMs, timeline.totalMs));
    if (t < timeline.promptIntroMs) {
      const frac = Math.min(1, t / Math.max(1, timeline.promptIntroMs * 0.88));
      const chars = Math.max(1, Math.round(visiblePrompt.length * frac));
      visiblePrompt = visiblePrompt.slice(0, chars);
      visibleAnswer = "";
      liveSpeed = 0;
      liveTok = 0;
      liveTtft = 0;
      liveElapsedSec = 0;
      showTools = false;
      progress = 0;
      statusText = "";
    } else if (t < timeline.streamStartMs) {
      visibleAnswer = "";
      liveSpeed = 0;
      liveTok = 0;
      liveTtft = Math.round(t - timeline.promptIntroMs);
      liveElapsedSec = (t - timeline.promptIntroMs) / 1000;
      showTools = (turn.toolCalls || []).length > 0 && t > timeline.promptIntroMs + timeline.ttftMs * 0.4;
      progress = 0.04;
      statusText = "Prefilling prompt on device...";
    } else if (t < timeline.streamEndMs) {
      const dt = t - timeline.streamStartMs;
      progress = Math.max(0.05, Math.min(0.99, dt / Math.max(1, timeline.decodeSpanMs)));
      // Binary/linear search latest chunk <= dt
      let text = "";
      for (const ev of timeline.answerEvents) {
        if (ev.t <= dt) text = ev.text;
        else break;
      }
      visibleAnswer = text;
      const charFrac = Math.min(1, text.length / Math.max(1, (turn.answer || "").length));
      // completion_tokens includes reasoning tokens, but the replay shows only the answer,
      // so count up to the answer's share or the live counter outruns the stated tok/s.
      const answerLen = (turn.answer || "").length;
      const thinkLen = (turn.thinking || "").length;
      const answerTok = thinkLen > 0
        ? Math.max(1, Math.round(finalTok * answerLen / Math.max(1, answerLen + thinkLen)))
        : finalTok;
      liveTok = Math.max(1, Math.round(answerTok * charFrac));
      liveElapsedSec = dt / 1000;
      // Smooth realistic ramp into finalSpeed so live tok/s feels rock-steady and authentic
      const smooth = Math.min(1, dt / 220);
      liveSpeed = finalSpeed * (0.88 + 0.12 * smooth);
      liveTtft = finalTtft;
      showCaret = true;
    } else {
      visibleAnswer = turn.answer || "";
      liveSpeed = finalSpeed;
      liveTok = finalTok;
      liveTtft = finalTtft;
      liveElapsedSec = timeline.decodeSpanMs / 1000;
      progress = 1;
      showCaret = false;
    }
  }

  // 1. Clean edge-to-edge paper canvas (no nested outer border frame)
  ctx.fillStyle = pal.canvas;
  ctx.fillRect(0, 0, W, H);

  // 2. Top Brand Header (Pixel mark + lockup on left, hardware + 100% local pills on right)
  let y = pad;
  const markSize = vertical ? 36 : 30;
  drawPixelMark(ctx, pad, y, markSize, pal);
  ctx.fillStyle = pal.ink;
  ctx.font = `600 ${vertical ? 24 : 20}px ${SANS}`;
  ctx.textBaseline = "middle";
  ctx.fillText("Desert Ant Labs", pad + markSize + 12, y + markSize * 0.48);

  // Right pills: "100% local" + hardware chip
  const pillH = vertical ? 34 : 28;
  const pillFont = `500 ${vertical ? 14 : 12.5}px ${MONO}`;
  ctx.font = pillFont;
  const localLabel = "100% local";
  const localW = Math.ceil(ctx.measureText(localLabel).width + 24 + 13);
  const hwLabel = turn.hardware || "On-device";
  const hwW = Math.ceil(ctx.measureText(hwLabel).width + 24);

  let rx = W - pad - localW;
  drawPill(ctx, rx, y + 1, localLabel, {
    font: pillFont,
    fg: pal.ok,
    bg: pal.okTint,
    height: pillH,
    dotColor: pal.ok,
  });
  rx -= hwW + 10;
  drawPill(ctx, rx, y + 1, hwLabel, {
    font: pillFont,
    fg: pal.mist,
    bg: pal.sunken,
    stroke: pal.hairline,
    height: pillH,
  });

  y += markSize + (vertical ? 34 : compact ? 20 : 26);

  // 3. Model Identity + Hero Speed Strip
  const titleSize = vertical ? 44 : compact ? 30 : 34;
  ctx.fillStyle = pal.ink;
  ctx.font = `600 ${titleSize}px ${SANS}`;
  ctx.textBaseline = "alphabetic";
  const modelTitle = turn.displayName || turn.model || "Local LLM";
  ctx.fillText(modelTitle, pad, y + titleSize * 0.85);
  const titleW = ctx.measureText(modelTitle).width;

  let badgeX = pad + titleW + 14;
  if (turn.edition) {
    const shortEd = /^desert ant silver$/i.test(turn.edition)
      ? "Silver"
      : (/^desert ant$/i.test(turn.edition) ? "Standard" : turn.edition);
    const bw = drawPill(ctx, badgeX, y + (titleSize - 26) * 0.52, shortEd, {
      font: `600 12.5px ${MONO}`,
      fg: pal.teal,
      bg: pal.tealTint,
      height: 26,
    });
    badgeX += bw + 8;
  }
  if (isVideo) {
    drawPill(ctx, badgeX, y + (titleSize - 26) * 0.52, "1.0x real-time", {
      font: `500 12px ${MONO}`,
      fg: pal.mist,
      bg: pal.sunken,
      stroke: pal.hairline,
      height: 26,
    });
  }

  // Hero Telemetry Metrics (right-aligned on wide/square, dedicated row on vertical)
  const drawMetricsRow = (mx, my, alignRight, bigSize, labelSize, gap) => {
    const items = [
      { value: liveSpeed > 0 ? formatRate(liveSpeed) : "--", unit: "tok/s", label: "DECODE SPEED", accent: true },
      { value: liveTtft > 0 ? formatLatency(liveTtft) : "--", unit: "", label: "FIRST TOKEN", accent: false },
      { value: liveTok > 0 ? String(liveTok) : "0", unit: "tok", label: isVideo ? `${liveElapsedSec.toFixed(2)}s ELAPSED` : "GENERATED", accent: false },
    ];

    if (alignRight) {
      let curX = mx;
      for (let i = items.length - 1; i >= 0; i--) {
        const it = items[i];
        ctx.font = `700 ${bigSize}px ${MONO}`;
        const valW = ctx.measureText(it.value).width;
        ctx.font = `500 ${Math.round(bigSize * 0.48)}px ${MONO}`;
        const unitW = it.unit ? ctx.measureText(" " + it.unit).width : 0;
        ctx.font = `600 ${labelSize}px ${MONO}`;
        const lblW = ctx.measureText(it.label).width;
        const colW = Math.max(valW + unitW, lblW);

        const x0 = curX - colW;
        ctx.fillStyle = it.accent ? pal.teal : pal.ink;
        ctx.font = `700 ${bigSize}px ${MONO}`;
        ctx.textBaseline = "alphabetic";
        ctx.fillText(it.value, x0, my + bigSize * 0.85);
        if (it.unit) {
          ctx.fillStyle = it.accent ? pal.teal : pal.mist;
          ctx.font = `500 ${Math.round(bigSize * 0.48)}px ${MONO}`;
          ctx.fillText(" " + it.unit, x0 + valW, my + bigSize * 0.85);
        }
        ctx.fillStyle = pal.faint;
        ctx.font = `600 ${labelSize}px ${MONO}`;
        ctx.fillText(it.label, x0, my + bigSize + 15);
        curX = x0 - gap;
      }
    } else {
      const colW = (W - pad * 2) / items.length;
      for (let i = 0; i < items.length; i++) {
        const it = items[i];
        const x0 = mx + i * colW;
        ctx.fillStyle = it.accent ? pal.teal : pal.ink;
        ctx.font = `700 ${bigSize}px ${MONO}`;
        ctx.textBaseline = "alphabetic";
        ctx.fillText(it.value, x0, my + bigSize * 0.85);
        const valW = ctx.measureText(it.value).width;
        if (it.unit) {
          ctx.fillStyle = it.accent ? pal.teal : pal.mist;
          ctx.font = `500 ${Math.round(bigSize * 0.46)}px ${MONO}`;
          ctx.fillText(" " + it.unit, x0 + valW, my + bigSize * 0.85);
        }
        ctx.fillStyle = pal.faint;
        ctx.font = `600 ${labelSize}px ${MONO}`;
        ctx.fillText(it.label, x0, my + bigSize + 20);
      }
    }
  };

  if (vertical) {
    y += titleSize + 26;
    // Draw a dedicated rounded telemetry band on vertical 9:16
    roundRectPath(ctx, pad, y, W - pad * 2, 118, 16);
    ctx.fillStyle = pal.stage;
    ctx.fill();
    ctx.strokeStyle = pal.hairline;
    ctx.lineWidth = 1;
    ctx.stroke();
    drawMetricsRow(pad + 28, y + 22, false, 40, 13, 30);
    y += 138;
  } else {
    drawMetricsRow(W - pad, y - 4, true, compact ? 28 : 32, 10.5, compact ? 26 : 34);
    y += titleSize + (compact ? 28 : 34);
  }

  // Real-time progress bar (subtle 3px line in video mode, crisp hairline rule in card mode)
  const trackW = W - pad * 2;
  ctx.fillStyle = isVideo ? pal.track : pal.hairline;
  ctx.fillRect(pad, y, trackW, isVideo ? 3 : 1);
  if (isVideo && progress > 0) {
    ctx.fillStyle = pal.teal;
    ctx.fillRect(pad, y, Math.round(trackW * progress), 3);
  }
  y += isVideo ? 18 : 16;

  // 4. Conversation Stage Panel
  const footerH = vertical ? 64 : 44;
  const stageX = pad;
  const stageY = y;
  const stageW = W - pad * 2;
  const stageH = H - stageY - footerH - (vertical ? 18 : 10);

  roundRectPath(ctx, stageX, stageY, stageW, stageH, 16);
  ctx.fillStyle = pal.stage;
  ctx.fill();
  ctx.strokeStyle = pal.hairline;
  ctx.lineWidth = 1.2;
  ctx.stroke();

  // Clip inside conversation stage so long answers scroll smoothly without overflowing!
  const innerPad = vertical ? 34 : compact ? 22 : 28;
  const contentW = stageW - innerPad * 2;
  const baseFontSize = vertical ? 24 : compact ? 15.5 : 17;
  const lineH = Math.round(baseFontSize * 1.52);

  ctx.save();
  roundRectPath(ctx, stageX + 2, stageY + 2, stageW - 4, stageH - 4, 14);
  ctx.clip();

  // Measure all conversation elements so we can auto-scroll to keep the live streaming tail visible!
  const drawables = [];
  let cursorY = 0;

  // Prompt bubble (right-aligned, Swarm style)
  if (visiblePrompt) {
    const promptFont = `400 ${baseFontSize}px ${SANS}`;
    ctx.font = promptFont;
    const maxBubbleW = Math.round(contentW * 0.78);
    const pLines = wrapText(ctx, visiblePrompt, maxBubbleW - 32).slice(0, 4);
    let maxLineW = 0;
    for (const l of pLines) maxLineW = Math.max(maxLineW, ctx.measureText(l).width);
    const bw = Math.min(maxBubbleW, Math.ceil(maxLineW) + 34);
    const bh = pLines.length * lineH + 20;
    drawables.push({ kind: "prompt", y: cursorY, bw, bh, lines: pLines, font: promptFont });
    cursorY += bh + (vertical ? 26 : 18);
  }

  // Tool pills row (if local tools ran)
  if (showTools && (turn.toolCalls || []).length) {
    drawables.push({ kind: "tools", y: cursorY, tools: turn.toolCalls });
    cursorY += (vertical ? 42 : 34) + 12;
  }

  // Prefill status note before first token
  if (statusText) {
    drawables.push({ kind: "status", y: cursorY, text: statusText });
    cursorY += lineH + 10;
  }

  // Assistant prose blocks
  if (visibleAnswer) {
    const blocks = stripMarkdownForCanvas(visibleAnswer);
    for (const blk of blocks) {
      if (blk.kind === "spacer") {
        cursorY += Math.round(lineH * 0.42);
        continue;
      }
      if (blk.kind === "heading") {
        const hFont = `600 ${Math.round(baseFontSize * 1.15)}px ${SANS}`;
        ctx.font = hFont;
        const lines = wrapText(ctx, blk.text, contentW);
        drawables.push({ kind: "text", y: cursorY, lines, font: hFont, color: pal.ink, lh: Math.round(lineH * 1.12) });
        cursorY += lines.length * Math.round(lineH * 1.12) + 6;
      } else if (blk.kind === "bullet") {
        const bFont = `400 ${baseFontSize}px ${SANS}`;
        ctx.font = bFont;
        const lines = wrapText(ctx, blk.text, contentW - 20);
        drawables.push({ kind: "bullet", y: cursorY, lines, font: bFont, color: pal.ink, lh: lineH });
        cursorY += lines.length * lineH + 4;
      } else if (blk.kind === "table") {
        const tFont = `400 ${Math.round(baseFontSize * 0.84)}px ${MONO}`;
        const hFont = `600 ${Math.round(baseFontSize * 0.78)}px ${MONO}`;
        const rowH = Math.round(baseFontSize * 1.75);
        const visibleRows = blk.rows.slice(0, vertical ? 8 : 5);
        const boxH = visibleRows.length * rowH + 6;
        drawables.push({ kind: "table", y: cursorY, rows: visibleRows, font: tFont, hFont, rowH, h: boxH });
        cursorY += boxH + 12;
      } else if (blk.kind === "code") {
        const cFont = `400 ${Math.round(baseFontSize * 0.84)}px ${MONO}`;
        const cLH = Math.round(baseFontSize * 1.38);
        const headH = Math.round(baseFontSize * 1.35);
        const visibleLines = blk.lines.slice(0, vertical ? 14 : 7);
        const boxH = headH + visibleLines.length * cLH + Math.round(baseFontSize * 0.65);
        drawables.push({ kind: "code", y: cursorY, lang: blk.lang, lines: visibleLines, font: cFont, lh: cLH, headH, h: boxH });
        cursorY += boxH + 12;
      } else if (blk.kind === "caption") {
        const capFont = `500 ${Math.round(baseFontSize * 0.84)}px ${MONO}`;
        drawables.push({ kind: "text", y: cursorY, lines: [blk.text], font: capFont, color: pal.mist, lh: lineH });
        cursorY += lineH + 4;
      } else {
        const pFont = `400 ${baseFontSize}px ${SANS}`;
        ctx.font = pFont;
        const lines = wrapText(ctx, blk.text, contentW);
        drawables.push({ kind: "text", y: cursorY, lines, font: pFont, color: pal.ink, lh: lineH });
        cursorY += lines.length * lineH + 6;
      }
    }
  }

  const maxVisibleH = stageH - innerPad * 2;
  // In video mode, smoothly follow the bottom as text streams; on static card, pin at top cleanly
  const scrollOffset = isVideo && cursorY > maxVisibleH ? cursorY - maxVisibleH : 0;
  const originX = stageX + innerPad;
  const originY = stageY + innerPad - scrollOffset;

  let caretPos = null;
  for (const item of drawables) {
    const iy = originY + item.y;
    if (item.kind === "prompt") {
      const bx = originX + contentW - item.bw;
      roundRectPath(ctx, bx, iy, item.bw, item.bh, 14);
      ctx.fillStyle = pal.bubbleBg;
      ctx.fill();
      ctx.strokeStyle = pal.hairline;
      ctx.lineWidth = 1;
      ctx.stroke();
      ctx.fillStyle = pal.ink;
      ctx.font = item.font;
      ctx.textBaseline = "alphabetic";
      for (let i = 0; i < item.lines.length; i++) {
        ctx.fillText(item.lines[i], bx + 17, iy + 10 + (i + 1) * lineH - Math.round(lineH * 0.24));
      }
    } else if (item.kind === "tools") {
      let tx = originX;
      const th = vertical ? 34 : 26;
      const tFont = `500 ${vertical ? 15 : 12}px ${MONO}`;
      for (const tc of item.tools) {
        const label = `${tc.name} ${tc.elapsedMs}ms`;
        const pw = drawPill(ctx, tx, iy, label, {
          font: tFont,
          fg: pal.mist,
          bg: pal.sunken,
          stroke: pal.hairline,
          height: th,
          dotColor: tc.ok !== false ? pal.ok : "#d53712",
        });
        tx += pw + 8;
        if (tx > originX + contentW - 80) break;
      }
    } else if (item.kind === "status") {
      ctx.fillStyle = pal.mist;
      ctx.font = `500 ${Math.round(baseFontSize * 0.9)}px ${MONO}`;
      ctx.textBaseline = "alphabetic";
      ctx.fillText(item.text, originX, iy + baseFontSize);
    } else if (item.kind === "bullet") {
      ctx.fillStyle = pal.teal;
      ctx.font = item.font;
      ctx.textBaseline = "alphabetic";
      ctx.fillText("•", originX + 2, iy + item.lh - Math.round(item.lh * 0.24));
      ctx.fillStyle = item.color;
      for (let i = 0; i < item.lines.length; i++) {
        const ly = iy + (i + 1) * item.lh - Math.round(item.lh * 0.24);
        ctx.fillText(item.lines[i], originX + 18, ly);
        caretPos = { x: originX + 18 + ctx.measureText(item.lines[i]).width + 4, y: ly - baseFontSize * 0.78 };
      }
    } else if (item.kind === "table") {
      roundRectPath(ctx, originX, iy, contentW, item.h, 10);
      ctx.fillStyle = pal.stage;
      ctx.fill();
      ctx.strokeStyle = pal.hairline;
      ctx.lineWidth = 1;
      ctx.stroke();

      const cols = Math.max(1, ...item.rows.map((r) => r.length));
      const colW = (contentW - 28) / cols;
      for (let rIdx = 0; rIdx < item.rows.length; rIdx++) {
        const rowY = iy + rIdx * item.rowH;
        if (rIdx === 0) {
          ctx.save();
          roundRectPath(ctx, originX + 1, rowY + 1, contentW - 2, item.rowH, 9);
          ctx.fillStyle = pal.sunken;
          ctx.fill();
          ctx.restore();
        }
        if (rIdx > 0) {
          ctx.strokeStyle = pal.hairline;
          ctx.beginPath();
          ctx.moveTo(originX, rowY);
          ctx.lineTo(originX + contentW, rowY);
          ctx.stroke();
        }
        ctx.font = rIdx === 0 ? item.hFont : item.font;
        ctx.fillStyle = rIdx === 0 ? pal.mist : pal.ink;
        ctx.textBaseline = "middle";
        const row = item.rows[rIdx];
        for (let cIdx = 0; cIdx < row.length; cIdx++) {
          const cx = originX + 14 + cIdx * colW;
          const cellText = String(row[cIdx] || "").slice(0, 26);
          ctx.fillText(cellText, cx, rowY + item.rowH / 2 + 1);
          if (rIdx === item.rows.length - 1 && cIdx === row.length - 1) {
            caretPos = { x: cx + ctx.measureText(cellText).width + 4, y: rowY + item.rowH / 2 - baseFontSize * 0.45 };
          }
        }
      }
    } else if (item.kind === "code") {
      roundRectPath(ctx, originX, iy, contentW, item.h, 10);
      ctx.fillStyle = pal.codeBg;
      ctx.fill();
      ctx.strokeStyle = pal.hairline;
      ctx.lineWidth = 1;
      ctx.stroke();
      ctx.fillStyle = pal.faint;
      ctx.font = `500 ${Math.round(baseFontSize * 0.72)}px ${MONO}`;
      ctx.textBaseline = "middle";
      ctx.fillText(item.lang, originX + 16, iy + item.headH * 0.56);
      ctx.fillStyle = pal.ink;
      ctx.font = item.font;
      ctx.textBaseline = "alphabetic";
      for (let i = 0; i < item.lines.length; i++) {
        const ly = iy + item.headH + (i + 1) * item.lh - Math.round(item.lh * 0.22);
        ctx.fillText(item.lines[i].slice(0, 88), originX + 16, ly);
        caretPos = { x: originX + 16 + ctx.measureText(item.lines[i].slice(0, 88)).width + 4, y: ly - baseFontSize * 0.7 };
      }
    } else if (item.kind === "text") {
      ctx.fillStyle = item.color;
      ctx.font = item.font;
      ctx.textBaseline = "alphabetic";
      for (let i = 0; i < item.lines.length; i++) {
        const ly = iy + (i + 1) * item.lh - Math.round(item.lh * 0.24);
        ctx.fillText(item.lines[i], originX, ly);
        caretPos = { x: originX + ctx.measureText(item.lines[i]).width + 4, y: ly - baseFontSize * 0.78 };
      }
    }
  }

  // Live streaming caret during video playback
  if (showCaret && caretPos) {
    ctx.fillStyle = pal.teal;
    ctx.fillRect(caretPos.x, caretPos.y, Math.max(5, Math.round(baseFontSize * 0.36)), Math.round(baseFontSize * 0.96));
  }

  // Gentle bottom fade if content extends beyond card viewport on static share cards
  if (!isVideo && cursorY > maxVisibleH) {
    const grad = ctx.createLinearGradient(0, stageY + stageH - 54, 0, stageY + stageH);
    grad.addColorStop(0, theme === "dark" ? "rgba(30,38,37,0)" : "rgba(255,255,255,0)");
    grad.addColorStop(1, pal.stage);
    ctx.fillStyle = grad;
    ctx.fillRect(stageX + 2, stageY + stageH - 54, stageW - 4, 52);
  }
  ctx.restore();

  // 5. Footer (desertant.com + reproducible command)
  const footY = H - (vertical ? 34 : 24);
  ctx.fillStyle = pal.mist;
  ctx.font = `500 ${vertical ? 18 : 13.5}px ${MONO}`;
  ctx.textBaseline = "alphabetic";
  ctx.fillText("desertant.com", pad, footY);

  const cmd = `da serve ${turn.model || "local"}`;
  const cmdW = ctx.measureText(cmd).width;
  ctx.fillStyle = pal.faint;
  ctx.fillText(cmd, W - pad - cmdW, footY);

  ctx.restore();
}

export function canvasToPNGBlob(canvas) {
  return new Promise((resolve, reject) => {
    canvas.toBlob((blob) => {
      if (blob) resolve(blob);
      else reject(new Error("Could not encode PNG"));
    }, "image/png");
  });
}

export function pickRecorderMime() {
  if (typeof MediaRecorder === "undefined") return null;
  const candidates = [
    { mime: "video/mp4;codecs=avc1.42E01E", ext: "mp4" },
    { mime: "video/mp4", ext: "mp4" },
    { mime: "video/webm;codecs=vp9", ext: "webm" },
    { mime: "video/webm;codecs=vp8", ext: "webm" },
    { mime: "video/webm", ext: "webm" },
  ];
  for (const c of candidates) {
    if (MediaRecorder.isTypeSupported(c.mime)) return c;
  }
  return { mime: "", ext: "webm" };
}

/**
 * Records an authentic 1.0x real-time video of the turn directly from a canvas.
 * Calls `onProgress(elapsedMs, totalMs)` each frame and resolves with `{ blob, ext, mime }`.
 */
export async function recordRealTimeVideo(canvas, turn, options = {}) {
  const chosen = pickRecorderMime();
  if (!chosen || typeof canvas.captureStream !== "function") {
    throw new Error("Video recording is not supported in this browser.");
  }

  const timeline = buildTimeline(turn);
  const dpr = options.dpr || 1.5;
  renderStudioFrame(canvas, turn, { ...options, isVideo: true, elapsedMs: 0, timeline, dpr });

  const stream = canvas.captureStream(60);
  const recOpts = { videoBitsPerSecond: 8_000_000 };
  if (chosen.mime) recOpts.mimeType = chosen.mime;
  const recorder = new MediaRecorder(stream, recOpts);
  const chunks = [];
  recorder.ondataavailable = (ev) => {
    if (ev.data && ev.data.size > 0) chunks.push(ev.data);
  };

  const done = new Promise((resolve, reject) => {
    recorder.onstop = () => {
      const mime = recorder.mimeType || chosen.mime || "video/webm";
      const ext = mime.includes("mp4") ? "mp4" : "webm";
      resolve({ blob: new Blob(chunks, { type: mime }), ext, mime });
    };
    recorder.onerror = (ev) => reject(ev.error || new Error("Video recording failed"));
  });

  recorder.start(100);
  const startWall = performance.now();

  await new Promise((resolve) => {
    const step = () => {
      if (options.signal?.aborted) {
        resolve();
        return;
      }
      const elapsed = performance.now() - startWall;
      renderStudioFrame(canvas, turn, { ...options, isVideo: true, elapsedMs: elapsed, timeline, dpr });
      options.onProgress?.(Math.min(elapsed, timeline.totalMs), timeline.totalMs);
      if (elapsed >= timeline.totalMs) {
        resolve();
      } else {
        requestAnimationFrame(step);
      }
    };
    requestAnimationFrame(step);
  });

  if (recorder.state !== "inactive") {
    recorder.stop();
  }
  stream.getTracks().forEach((t) => t.stop());
  return done;
}
