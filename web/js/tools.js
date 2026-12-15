/* Tool registry and execution runtime for the Desert Ant web chat.
 * Discovers on-device Desert Ant specialist tools from GET /v1/tools and pairs
 * them with two safe local utility tools (get_current_time, calculate). */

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

/** Loads local built-in tools plus Desert Ant specialist tools exposed by da serve. */
export async function loadAvailableTools() {
  const list = [...BUILTIN_TOOLS];
  try {
    const resp = await fetch("/v1/tools");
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
    // Server may not expose /v1/tools on older builds; built-ins still work.
  }
  return list;
}

/** Returns a concise one-line argument summary for a tool call card header. */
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

/** Safe recursive-descent arithmetic evaluator (no eval / Function). */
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

/** Executes a single tool call locally or via POST /v1/specialists/<id>. */
export async function executeToolCall(call, signal) {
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

    // Opt-in read-only workspace folder tools via /v1/workspace/<name>
    if (name.startsWith("workspace_")) {
      const resp = await fetch(`/v1/workspace/${encodeURIComponent(name)}`, {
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
    }

    // On-device Desert Ant specialist model via /v1/specialists/<id>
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
    return {
      ok: false,
      content: JSON.stringify({ error: err?.message || String(err) }),
      elapsedMs: Math.round(performance.now() - t0),
    };
  }
}
