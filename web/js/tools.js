/* Tools for Web Chat: loads the tools da serve offers from GET /v1/tools, adds
 * two built-in tools (get_current_time, calculate), and runs tool calls. */

const BUILTIN_TOOLS = [
  {
    type: "function",
    local: true,
    function: {
      name: "get_current_time",
      description: "Returns the user's current local date, time, and timezone.",
      parameters: {
        type: "object",
        properties: {},
      },
    },
  },
  {
    type: "function",
    local: true,
    function: {
      name: "calculate",
      description: "Evaluates a mathematical expression using standard arithmetic and math functions (sqrt, sin, cos, log, abs, round, pow, pi, e).",
      parameters: {
        type: "object",
        properties: {
          expression: {
            type: "string",
            description: "Mathematical expression to evaluate, such as (1827 - 1221) / 1221 * 100.",
          },
        },
        required: ["expression"],
      },
    },
  },
];

/** Loads local built-in tools plus Desert Ant tools exposed by da serve (compact specialist dispatcher for smaller models). */
export async function loadAvailableTools() {
  const list = [...BUILTIN_TOOLS];
  try {
    const resp = await fetch("/v1/tools?compact=1");
    if (resp.ok) {
      const data = await resp.json();
      if (Array.isArray(data.data)) {
        for (const t of data.data) {
          if (t?.function?.name) {
            list.push({ type: "function", specialist: true, function: t.function });
          }
        }
      }
    }
  } catch {
    // Without /v1/tools, the built-in tools still work.
  }
  return list;
}

/** Returns a one-line argument summary for a tool card header. */
export function summarizeToolArgs(rawArgs) {
  let obj = rawArgs;
  if (typeof rawArgs === "string") {
    try {
      obj = JSON.parse(rawArgs);
    } catch {
      return rawArgs.slice(0, 80);
    }
  }
  if (!obj || typeof obj !== "object") return "";
  const entries = Object.entries(obj);
  if (!entries.length) return "";
  return entries
    .slice(0, 2)
    .map(([k, v]) => {
      const val = typeof v === "string" ? v : JSON.stringify(v);
      const short = val.length > 48 ? val.slice(0, 48) + "..." : val;
      return `${k}=${short}`;
    })
    .join(" ");
}

/** Pretty-prints a JSON string or object for the expandable tool card details. */
export function formatJSON(val) {
  if (typeof val === "string") {
    try {
      return JSON.stringify(JSON.parse(val), null, 2);
    } catch {
      return val;
    }
  }
  try {
    return JSON.stringify(val, null, 2);
  } catch {
    return String(val);
  }
}

function parseToolArgs(rawArgs) {
  if (!rawArgs) return {};
  if (typeof rawArgs === "object") return rawArgs;
  try {
    const parsed = JSON.parse(rawArgs);
    return parsed && typeof parsed === "object" ? parsed : {};
  } catch {
    return {};
  }
}

function shortPathLabel(rawPath) {
  const s = String(rawPath || "").trim().replace(/\/+$/, "");
  if (!s) return "";
  const parts = s.split("/").filter(Boolean);
  return parts.length > 0 ? parts[parts.length - 1] : s;
}

function shortHostLabel(rawURL) {
  const s = String(rawURL || "").trim();
  if (!s) return "";
  try {
    const u = new URL(s);
    return u.hostname || s;
  } catch {
    return s.length > 36 ? s.slice(0, 33) + "..." : s;
  }
}

const SPECIALIST_VERBS = {
  redact: { past: "Redacted", active: "Redacting text" },
  title: { past: "Titled", active: "Generating title" },
  gist: { past: "Tagged topics", active: "Tagging topics" },
  summary: { past: "Summarized", active: "Summarizing" },
  summarize: { past: "Summarized", active: "Summarizing" },
  voz: { past: "Transcribed", active: "Transcribing audio" },
  transcribe: { past: "Transcribed", active: "Transcribing audio" },
  whisper: { past: "Transcribed", active: "Transcribing audio" },
  asr: { past: "Transcribed", active: "Transcribing audio" },
  translate: { past: "Translated", active: "Translating" },
  emo: { past: "Suggested emoji", active: "Suggesting emoji" },
  emotion: { past: "Suggested emoji", active: "Suggesting emoji" },
  tongue: { past: "Detected language", active: "Detecting language" },
  lang: { past: "Detected language", active: "Detecting language" },
  language: { past: "Detected language", active: "Detecting language" },
  clear: { past: "Cleaned audio", active: "Cleaning audio" },
  denoise: { past: "Cleaned audio", active: "Cleaning audio" },
  uhm: { past: "Found fillers", active: "Finding fillers" },
  filler: { past: "Found fillers", active: "Finding fillers" },
  groove: { past: "Analyzed music", active: "Analyzing music" },
  eye: { past: "Analyzed image", active: "Analyzing image" },
  ocr: { past: "Read image", active: "Reading image" },
  face: { past: "Detected faces", active: "Detecting faces" },
  who: { past: "Diarized speakers", active: "Diarizing speakers" },
  ear: { past: "Detected spoken language", active: "Detecting spoken language" },
  clips: { past: "Extracted clips", active: "Extracting clips" },
  toxic: { past: "Checked safety", active: "Checking safety" },
  moderator: { past: "Checked image", active: "Checking image" },
  embed: { past: "Embedded", active: "Embedding text" },
};

/**
 * Describes one tool call in plain words ({ verb, target, activeLabel }) so a
 * turn's steps fold into a single readable line such as:
 * "Read bench.md and post.md, edited post.md".
 */
export function describeToolStep(call) {
  const name = String(call?.function?.name || call?.name || "").trim();
  const args = parseToolArgs(call?.function?.arguments ?? call?.arguments);

  if (name === "workspace_read_file") {
    const file = shortPathLabel(args.path) || "file";
    return { verb: "Read", target: file, activeLabel: `Reading ${file}` };
  }
  if (name === "workspace_list_files") {
    const dir = shortPathLabel(args.path || args.directory) || "files";
    return { verb: "Listed", target: dir, activeLabel: `Listing ${dir}` };
  }
  if (name === "workspace_search_files" || name === "workspace_search" || name === "workspace_grep" || name === "workspace_find") {
    const raw = String(args.query || args.pattern || "").trim();
    const q = raw.length > 28 ? raw.slice(0, 25) + "..." : raw;
    const isSymbols = Boolean(args.symbols);
    const target = q ? `"${q}"` : (isSymbols ? "symbols" : "files");
    return isSymbols
      ? { verb: "Found symbols for", target, activeLabel: q ? `Finding symbols for "${q}"` : "Finding symbols" }
      : { verb: "Searched for", target, activeLabel: q ? `Searching for "${q}"` : "Searching files" };
  }
  if (name === "workspace_edit_file") {
    const file = shortPathLabel(args.path) || "file";
    return { verb: "Edited", target: file, activeLabel: `Editing ${file}` };
  }
  if (name === "workspace_edit_document") {
    const file = shortPathLabel(args.path) || "document";
    return { verb: "Edited document", target: file, activeLabel: `Editing ${file}` };
  }
  if (name === "render_report") {
    const file = shortPathLabel(args.path || args.output_path) || "report.html";
    return { verb: "Rendered report", target: file, activeLabel: `Rendering ${file}` };
  }
  if (name === "scratchpad") {
    const label = String(args.title || args.id || "sketch").trim();
    const short = label.length > 32 ? label.slice(0, 29) + "..." : label;
    if (args.old_string) {
      return { verb: "Updated sketch", target: short, activeLabel: `Updating ${short}` };
    }
    return { verb: "Sketched", target: short, activeLabel: `Sketching ${short}` };
  }
  if (name === "workspace_write_file") {
    const file = shortPathLabel(args.path) || "file";
    const isAppend = Boolean(args.append) || String(args.mode || "").toLowerCase() === "append";
    return isAppend
      ? { verb: "Appended to", target: file, activeLabel: `Appending to ${file}` }
      : { verb: "Wrote", target: file, activeLabel: `Writing ${file}` };
  }
  if (name === "workspace_run") {
    const raw = String(args.purpose || args.command || "command").trim();
    const label = raw.length > 36 ? raw.slice(0, 33) + "..." : raw;
    return { verb: "Ran", target: label, activeLabel: `Running ${label}` };
  }
  if (name === "run_specialist") {
    const id = String(args.specialist || args.model || "specialist").trim().toLowerCase();
    const spec = SPECIALIST_VERBS[id];
    const textSpecialists = new Set(["redact", "gist", "toxic", "tongue", "moderator", "title", "emo"]);
    const target = textSpecialists.has(id)
      ? "text"
      : (shortPathLabel(args.input || args.path || "") || id);
    if (spec) return { verb: spec.past, target, activeLabel: spec.active };
    return { verb: `Ran ${id}`, target, activeLabel: `Running ${id}` };
  }
  if (name === "workspace_git") {
    const act = String(args.action || "").trim().toLowerCase();
    const target = shortPathLabel(args.path) || (Array.isArray(args.paths) && args.paths.length ? shortPathLabel(args.paths[0]) : "") || String(args.branch || args.ref || "").trim();
    const map = {
      status: { past: "Checked git status", active: "Checking git status" },
      diff: { past: args.staged ? "Inspected staged diff" : "Inspected git diff", active: "Inspecting git diff" },
      log: { past: "Viewed git log", active: "Viewing git log" },
      show: { past: "Inspected commit", active: "Inspecting commit" },
      blame: { past: "Checked git blame", active: "Checking git blame" },
      branch: { past: "Listed git branches", active: "Listing git branches" },
      stash_list: { past: "Listed git stashes", active: "Listing git stashes" },
      stage: { past: "Staged files", active: "Staging files" },
      add: { past: "Staged files", active: "Staging files" },
      unstage: { past: "Unstaged files", active: "Unstaging files" },
      commit: { past: "Committed changes", active: "Committing changes" },
      checkout: { past: "Switched branch", active: "Switching branch" },
      switch: { past: "Switched branch", active: "Switching branch" },
      discard: { past: "Discarded changes", active: "Discarding changes" },
      stash: { past: args.stash_action === "pop" ? "Popped git stash" : "Stashed changes", active: args.stash_action === "pop" ? "Popping git stash" : "Stashing changes" },
    };
    const entry = map[act] || { past: `Ran git ${act || "command"}`, active: `Running git ${act || "command"}` };
    return {
      verb: entry.past,
      target,
      activeLabel: target ? `${entry.active} (${target})` : entry.active,
    };
  }
  if (name === "web_search") {
    const q = String(args.query || "").trim();
    const short = q.length > 36 ? q.slice(0, 33) + "..." : q;
    return {
      verb: "Searched",
      target: short || "web",
      activeLabel: short ? `Searching web for ${short}` : "Searching web",
    };
  }
  if (name === "web_fetch") {
    const host = shortHostLabel(args.url) || "page";
    return { verb: "Fetched", target: host, activeLabel: `Fetching ${host}` };
  }
  if (name === "get_current_time") {
    return { verb: "Checked", target: "time", activeLabel: "Checking time" };
  }
  if (name === "calculate") {
    const expr = String(args.expression || args.expr || "").trim();
    const short = expr.length > 24 ? expr.slice(0, 21) + "..." : expr;
    return { verb: "Calculated", target: short || "expression", activeLabel: "Calculating" };
  }
  if (name.startsWith("desertant_")) {
    const specId = name.slice("desertant_".length).toLowerCase();
    const mapped = SPECIALIST_VERBS[specId];
    if (mapped) {
      const fileTarget = shortPathLabel(args.path || args.file || args.audio_path || args.image_path);
      return {
        verb: mapped.past,
        target: fileTarget,
        activeLabel: fileTarget ? `${mapped.active} (${fileTarget})` : mapped.active,
      };
    }
    const label = specId || name;
    return { verb: "Ran", target: label, activeLabel: `Running ${label}` };
  }
  return { verb: "Ran", target: name || "tool", activeLabel: `Running ${name || "tool"}` };
}

export function describeActiveToolStep(call) {
  return describeToolStep(call).activeLabel;
}

/**
 * Folds an ordered list of tool calls into one plain-language line, merging
 * consecutive calls with the same verb:
 * "Read bench.md and post.md, edited post.md".
 */
export function summarizeToolSteps(calls) {
  if (!Array.isArray(calls) || calls.length === 0) return "";
  const groups = [];
  for (const call of calls) {
    const step = describeToolStep(call);
    const prev = groups[groups.length - 1];
    if (prev && prev.verb === step.verb) {
      if (step.target && !prev.targets.includes(step.target)) {
        prev.targets.push(step.target);
      }
      prev.count += 1;
    } else {
      groups.push({
        verb: step.verb,
        targets: step.target ? [step.target] : [],
        count: 1,
      });
    }
  }

  return groups
    .map((g, idx) => {
      const verb = idx === 0 ? g.verb : g.verb.charAt(0).toLowerCase() + g.verb.slice(1);
      if (g.targets.length === 0) {
        return g.count > 1 ? `${verb} (${g.count}x)` : verb;
      }
      if (g.targets.length === 1) {
        return `${verb} ${g.targets[0]}`;
      }
      if (g.targets.length === 2) {
        return `${verb} ${g.targets[0]} and ${g.targets[1]}`;
      }
      if (g.targets.length === 3) {
        return `${verb} ${g.targets[0]}, ${g.targets[1]}, and ${g.targets[2]}`;
      }
      return `${verb} ${g.targets[0]}, ${g.targets[1]}, and ${g.targets.length - 2} more`;
    })
    .join(", ");
}

/** Builds a compact unified-style diff string for expanded edit/write tool cards. */
export function buildCompactDiff(beforeText, afterText, maxLines = 48) {
  const before = String(beforeText ?? "").replace(/\r\n/g, "\n").split("\n");
  const after = String(afterText ?? "").replace(/\r\n/g, "\n").split("\n");
  let start = 0;
  while (start < before.length && start < after.length && before[start] === after[start]) {
    start++;
  }
  let endBefore = before.length - 1;
  let endAfter = after.length - 1;
  while (endBefore >= start && endAfter >= start && before[endBefore] === after[endAfter]) {
    endBefore--;
    endAfter--;
  }
  if (start > endBefore && start > endAfter) return "";

  const out = [];
  const ctxStart = Math.max(0, start - 2);
  for (let i = ctxStart; i < start; i++) out.push(`  ${before[i]}`);
  for (let i = start; i <= endBefore; i++) out.push(`- ${before[i]}`);
  for (let i = start; i <= endAfter; i++) out.push(`+ ${after[i]}`);
  const ctxEnd = Math.min(after.length - 1, endAfter + 2);
  for (let i = endAfter + 1; i <= ctxEnd; i++) out.push(`  ${after[i]}`);

  if (out.length > maxLines) {
    const omitted = out.length - maxLines;
    return out.slice(0, maxLines).join("\n") + `\n... (${omitted} more lines)`;
  }
  return out.join("\n");
}

/** Recursive-descent arithmetic evaluator, so model input never reaches eval or Function. */
function safeCalculate(expr) {
  const src = String(expr || "").replace(/\s+/g, "");
  if (!src || src.length > 256) throw new Error("Expression is empty or too long.");
  let pos = 0;

  const CONSTS = { pi: Math.PI, e: Math.E };
  const FUNCS = {
    sqrt: Math.sqrt,
    abs: Math.abs,
    round: Math.round,
    floor: Math.floor,
    ceil: Math.ceil,
    sin: Math.sin,
    cos: Math.cos,
    tan: Math.tan,
    log: Math.log,
    log10: Math.log10,
    exp: Math.exp,
    pow: Math.pow,
    min: Math.min,
    max: Math.max,
  };

  function parseExpr() {
    let left = parseTerm();
    while (pos < src.length && (src[pos] === "+" || src[pos] === "-")) {
      const op = src[pos++];
      const right = parseTerm();
      left = op === "+" ? left + right : left - right;
    }
    return left;
  }

  function parseTerm() {
    let left = parsePower();
    while (pos < src.length && (src[pos] === "*" || src[pos] === "/" || src[pos] === "%")) {
      const op = src[pos++];
      const right = parsePower();
      if (op === "*") left *= right;
      else if (op === "/") left /= right;
      else left %= right;
    }
    return left;
  }

  function parsePower() {
    let base = parseUnary();
    if (pos < src.length && src[pos] === "^") {
      pos++;
      base = Math.pow(base, parsePower());
    }
    return base;
  }

  function parseUnary() {
    if (src[pos] === "+") { pos++; return parseUnary(); }
    if (src[pos] === "-") { pos++; return -parseUnary(); }
    return parsePrimary();
  }

  function parsePrimary() {
    if (src[pos] === "(") {
      pos++;
      const v = parseExpr();
      if (src[pos] !== ")") throw new Error("Missing closing parenthesis.");
      pos++;
      return v;
    }
    const num = src.slice(pos).match(/^(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?/i);
    if (num) {
      pos += num[0].length;
      return Number(num[0]);
    }
    const ident = src.slice(pos).match(/^[a-zA-Z_][a-zA-Z0-9_]*/);
    if (ident) {
      const name = ident[0].toLowerCase();
      pos += ident[0].length;
      if (src[pos] === "(") {
        const fn = FUNCS[name];
        if (!fn) throw new Error(`Unknown function: ${name}`);
        pos++;
        const args = [];
        if (src[pos] !== ")") {
          args.push(parseExpr());
          while (src[pos] === ",") {
            pos++;
            args.push(parseExpr());
          }
        }
        if (src[pos] !== ")") throw new Error("Missing closing parenthesis.");
        pos++;
        return fn(...args);
      }
      if (name in CONSTS) return CONSTS[name];
      throw new Error(`Unknown identifier: ${name}`);
    }
    throw new Error(`Unexpected token at position ${pos}`);
  }

  const value = parseExpr();
  if (pos !== src.length) throw new Error(`Unexpected character '${src[pos]}' at position ${pos}`);
  if (!Number.isFinite(value)) throw new Error("Result is not finite.");
  return value;
}

/** Runs one tool call: built-ins locally, working folder tools through /v1/workspace, specialists through /v1/specialists. */
export async function executeToolCall(call, signal, options = null) {
  const name = call?.function?.name || "";
  const t0 = performance.now();
  let args = {};
  try {
    args = typeof call?.function?.arguments === "string"
      ? (call.function.arguments.trim() ? JSON.parse(call.function.arguments) : {})
      : (call?.function?.arguments || {});
  } catch {
    args = {};
  }

  try {
    if (name === "get_current_time") {
      const now = new Date();
      const tz = Intl.DateTimeFormat().resolvedOptions().timeZone || "local";
      const payload = {
        iso: now.toISOString(),
        local: now.toLocaleString(),
        timezone: tz,
      };
      return { ok: true, content: JSON.stringify(payload), elapsedMs: Math.round(performance.now() - t0) };
    }

    if (name === "calculate") {
      const result = safeCalculate(args.expression || args.expr || "");
      return {
        ok: true,
        content: JSON.stringify({ expression: args.expression, result }),
        elapsedMs: Math.round(performance.now() - t0),
      };
    }

    if (name.startsWith("workspace_")) {
      const headers = { "Content-Type": "application/json" };
      if (name === "workspace_read_file" && Number(options?.maxReadBytes) > 0) {
        headers["X-Desert-Ant-Max-Read-Bytes"] = String(Math.floor(Number(options.maxReadBytes)));
      }
      const resp = await fetch(`/v1/workspace/${encodeURIComponent(name)}`, {
        method: "POST",
        headers,
        body: JSON.stringify(args),
        signal,
      });
      const text = await resp.text();
      return {
        ok: resp.ok,
        content: text,
        elapsedMs: Math.round(performance.now() - t0),
      };
    }

    // Anything else is a specialist model.
    const specialistID = name.startsWith("desertant_") ? name.slice("desertant_".length) : name;
    const resp = await fetch(`/v1/specialists/${encodeURIComponent(specialistID)}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(args),
      signal,
    });
    const text = await resp.text();
    return {
      ok: resp.ok,
      content: text,
      elapsedMs: Math.round(performance.now() - t0),
    };
  } catch (err) {
    if (signal?.aborted || err?.name === "AbortError") throw err;
    return {
      ok: false,
      content: JSON.stringify({ error: err?.message || String(err) }),
      elapsedMs: Math.round(performance.now() - t0),
    };
  }
}
