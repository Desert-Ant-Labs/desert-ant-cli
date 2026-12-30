/* ============================================================================
 * Shared Web Chat state, settings storage, DOM helpers, and UI utilities.
 * ============================================================================ */

export const BOOT = window.__DA_SERVE__ || {
  model: "local-model",
  displayName: "Desert Ant",
  edition: "Local",
  hardware: "On-device",
  isDiffusion: false,
};

export const STORAGE = {
  theme: "da.webchat.theme",
  canvasPalette: "da.webchat.canvasPalette",
  settings: "da.webchat.settings",
  toolbarMinimized: "da.webchat.toolbarMinimized",
};

export const CONTEXT_PRESETS = [16384, 32768, 65536, 131072, 262144, 524288, 1048576];

export const el = (id) => document.getElementById(id);

/** Opens a native <dialog> without auto-focusing the top-right close button. */
export function openDialogClean(dialog) {
  if (!dialog) return;
  if (!dialog.hasAttribute("tabindex")) dialog.setAttribute("tabindex", "-1");
  if (!dialog.open) dialog.showModal();
  dialog.focus({ preventScroll: true });
}

export function formatElapsed(seconds, { final = false } = {}) {
  const clamped = Math.max(0, Number(seconds) || 0);
  if (clamped >= 60) {
    const total = Math.floor(clamped);
    const mins = Math.floor(total / 60);
    const secs = String(total % 60).padStart(2, "0");
    return `${mins}m ${secs}s`;
  }
  if (final) {
    return clamped >= 10 ? `${Math.round(clamped)}s` : `${clamped.toFixed(1)}s`;
  }
  return `${Math.floor(clamped)}s`;
}

export function formatClock(seconds) {
  const total = Math.max(0, Math.floor(Number(seconds) || 0));
  const mins = Math.floor(total / 60);
  const secs = String(total % 60).padStart(2, "0");
  return `${mins}:${secs}`;
}

export function formatTokenCount(count) {
  const n = Math.max(0, Math.round(Number(count) || 0));
  if (n >= 1000) {
    const k = n / 1000;
    return k >= 100 ? `${Math.round(k)}k tokens` : `${k.toFixed(1)}k tokens`;
  }
  return `${n} tokens`;
}

// --- State -----------------------------------------------------------------

export function normalizeEditionKey(raw) {
  const s = String(raw || "").trim().toLowerCase();
  if (s === "standard" || s === "desert ant") return "standard";
  return "silver";
}

export function editionDisplayLabel(key) {
  return key === "standard" ? "Standard" : "Silver";
}

export function modelWireSpec(id, editionKey) {
  if (!id) return "";
  return editionKey ? `${id}:${editionKey}` : id;
}

const initialEditionKey = normalizeEditionKey(BOOT.edition);

export const state = {
  models: [{ id: BOOT.model, displayName: BOOT.displayName, edition: editionDisplayLabel(initialEditionKey), editionKey: initialEditionKey }],
  activeModel: BOOT.model,
  activeEdition: initialEditionKey,
  pickerEdition: initialEditionKey,
  loadedModel: modelWireSpec(BOOT.model, initialEditionKey),  // The model:edition the server has in memory
  loadingModel: null,       // The model:edition a preload is bringing in, if any
  modelWeightBytes: 0,      // Active model weight size in bytes from /health
  warmedModels: new Set(),  // Models that have completed at least one real turn since loading
  contextWindow: 32768,
  maxContextWindow: null,
  contextNote: null,
  contextMode: "auto",
  supportsVision: Boolean(BOOT.supportsVision),
  contextEngine: {
    sweetSpotTokens: 12288,
    modelTier: "small",
    kvHitRate: 0,
    kvCachedTokens: 0,
    lastFoldMs: null,
    lastFoldSaved: 0,
  },
  compaction: { summary: null, readFiles: [], modifiedFiles: [] },
  catalogByEdition: { silver: [], standard: [] },
  catalogLoaded: { silver: false, standard: false },
  canDownload: false,       // False when the server is reachable from other machines
  webEnabled: false,        // Opt-in per session; asks approval before each search or URL
  webSearchAuth: null,      // Cached /v1/web/search/status response
  permissions: {
    canConfigure: false,
    workspaceActive: false,
    workspaceName: null,
    workspaceWritable: false,
    autoEdit: false,
    alwaysAllowWeb: false,
    rules: [],
    protectedPaths: [],
    builtInProtected: [],
  },
  sessionId: null,
  sessionLoadSeq: 0,
  sessionSystemPrompt: null,
  sessionSaveChain: Promise.resolve(),
  sessionsAvailable: null,
  sessions: [],
  chatTitleExplicit: false,
  lastUserDisplayText: "",
  tavilyOAuthPending: false,
  tavilyOAuthStartedAt: 0,
  allowedWebHosts: new Set(),
  pulls: {},                // Downloads in progress: { ["id:edition"]: { completed, total, error } }
  isDiffusion: Boolean(BOOT.isDiffusion),
  runSeq: 0,
  chatSessionSeq: 0,
  chatTitle: null,
  chatTitleUpgraded: false,
  messages: [],        // OpenAI chat history sent to /v1/chat/completions
  attachments: [],     // Pending composer uploads: [{ url, path, name, mime }]
  queuedMessages: [],  // Follow-up messages queued while a reply is running: [{ id, text, attachments }]
  queueSeq: 0,
  allowedSessionCommands: new Set(), // Non-destructive command scopes approved for this chat only
  tools: [],           // Loaded from /v1/tools + built-ins
  slashOpen: false,
  slashIndex: 0,
  slashItems: [],
  skills: [
    { name: "proofread", description: "Fix grammar, typos, and awkward phrasing while preserving your voice", argumentsHint: "[@file or text]", category: "writing", preferredMode: null, source: "built-in" },
    { name: "tighten", description: "Make a draft shorter, clearer, and easier to scan without losing detail", argumentsHint: "[@file or section]", category: "writing", preferredMode: null, source: "built-in" },
    { name: "outline", description: "Draft a clear, structured heading outline before writing", argumentsHint: "<topic or @file>", category: "writing", preferredMode: "plan", source: "built-in" },
    { name: "summarize", description: "Distill key points, decisions, and open questions from a file or note", argumentsHint: "[@file or topic]", category: "writing", preferredMode: null, source: "built-in" },
    { name: "review", description: "Review recent Git changes or a file for bugs, edge cases, and clarity", argumentsHint: "[@file or diff]", category: "coding", preferredMode: "plan", source: "built-in" },
    { name: "explain", description: "Explain how a file, function, or section works in plain English", argumentsHint: "[@file or symbol]", category: "coding", preferredMode: null, source: "built-in" },
  ],
  skillsCanManage: false,
  mentionOpen: false,
  mentionIndex: 0,
  mentionItems: [],
  mentionRange: null,
  mentionReqSeq: 0,
  mentionTimer: null,
  mentionAbort: null,
  mode: "ask", // "ask" | "plan" | "auto-edit"
  modeUserSet: false,
  workspace: {
    active: Boolean(BOOT.workspace),
    displayName: BOOT.workspace || null,
    path: BOOT.workspacePath || null,
    writable: Boolean(BOOT.workspaceWritable),
    defaultPath: BOOT.defaultWorkspacePath || "~/DesertAnt",
  },
  settings: loadSettings(),
  theme: loadTheme(),
  busy: false,
  abortController: null,
  pinnedToBottom: true,
  lightboxZoom: 1,
  turns: [],           // Completed turns for Share Studio cards and 1.0x video replay
  recordArmed: false,
  studio: {
    turn: null,
    mode: "card",      // "card" | "video"
    format: "card",    // "card" | "landscape" | "square" | "vertical"
    theme: "light",    // "light" | "dark"
    previewRAF: null,
    recording: false,
    abortRecorder: null,
  },
};

export function loadSettings() {
  // 0.6 is what Qwen 3.5 asks for when it thinks; at 0.2 it repeats itself on long code answers.
  // maxTokens null means uncapped (server uses the remaining context window).
  const defaults = {
    systemPrompt: "",
    temperature: 0.6,
    maxTokens: null,
    reasoningEffort: "auto",
    tools: true,
    disabledTools: [],
    version: 4,
  };
  try {
    const raw = JSON.parse(localStorage.getItem(STORAGE.settings) || "null");
    if (!raw) return defaults;
    const merged = { ...defaults, ...raw };
    // Settings saved before version 4 carried the old 2048 or 16384 default caps; move them to uncapped.
    if ((!raw.version || raw.version < 4) && (raw.maxTokens === 16384 || raw.maxTokens === "16384" || Number(raw.maxTokens) <= 2048)) {
      merged.maxTokens = null;
    }
    // Settings saved before version 3 kept the old 0.2 default; move them to the new one.
    if ((!raw.version || raw.version < 3) && Number(raw.temperature) === 0.2) {
      merged.temperature = 0.6;
    }
    if (merged.maxTokens !== null && merged.maxTokens !== "" && merged.maxTokens !== undefined) {
      const parsedMax = Math.floor(Number(merged.maxTokens));
      merged.maxTokens = Number.isFinite(parsedMax) && parsedMax > 0 ? Math.max(64, parsedMax) : null;
    } else {
      merged.maxTokens = null;
    }
    merged.tools = typeof merged.tools === "boolean" ? merged.tools : true;
    merged.disabledTools = Array.isArray(merged.disabledTools)
      ? merged.disabledTools.filter((name) => typeof name === "string" && name.length > 0)
      : [];
    const validEfforts = new Set(["auto", "none", "low", "medium", "high"]);
    merged.reasoningEffort = validEfforts.has(merged.reasoningEffort) ? merged.reasoningEffort : "auto";
    merged.version = 4;
    return merged;
  } catch {
    return defaults;
  }
}

export function saveSettings() {
  try {
    localStorage.setItem(STORAGE.settings, JSON.stringify(state.settings));
  } catch {}
}

export function loadTheme() {
  try {
    const saved = localStorage.getItem(STORAGE.theme);
    if (saved === "light" || saved === "dark" || saved === "system") return saved;
  } catch {}
  return "system";
}

export function loadToolbarMinimized() {
  try {
    return localStorage.getItem(STORAGE.toolbarMinimized) === "1";
  } catch {}
  return false;
}


export function formatFileBytes(bytes) {
  if (!bytes || !Number.isFinite(bytes)) return "";
  if (bytes >= 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  return `${Math.max(1, Math.round(bytes / 1024))} KB`;
}

export function scrollToBottom(force = false) {
  if (!force && !state.pinnedToBottom) return;
  const scrollEl = el("scroll");
  if (!scrollEl) return;
  scrollEl.scrollTop = scrollEl.scrollHeight;
  if (force) el("jump-btn")?.classList.remove("is-visible");
}

export function flashCopiedBlock(block) {
  if (!block) return;
  block.dataset.copied = "true";
  clearTimeout(block._copyTimer);
  block._copyTimer = setTimeout(() => {
    delete block.dataset.copied;
  }, 1500);
}

export async function copyText(text, btn) {
  let ok = false;
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
      ok = true;
    }
  } catch {}
  if (!ok) {
    try {
      const ta = document.createElement("textarea");
      ta.value = text;
      ta.setAttribute("readonly", "");
      ta.style.position = "fixed";
      ta.style.top = "0";
      ta.style.left = "0";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.focus();
      ta.select();
      ta.setSelectionRange(0, ta.value.length);
      ok = document.execCommand("copy");
      ta.remove();
    } catch {}
  }
  if (!ok) {
    showToast("Could not access clipboard");
    return false;
  }
  if (btn) {
    const span = btn.querySelector("span");
    const prev = span?.textContent;
    btn.dataset.copied = "true";
    if (span) span.textContent = "Copied";
    setTimeout(() => {
      delete btn.dataset.copied;
      if (span && prev) span.textContent = prev;
    }, 1500);
  }
  return true;
}

let toastTimer = null;
export function showToast(message, tone = "") {
  const wrap = el("toast-wrap");
  const toast = wrap?.querySelector(".app-toast");
  if (toast) {
    toast.classList.remove("app-toast--success", "app-toast--warning", "app-toast--danger", "app-toast--info");
    if (tone) toast.classList.add(`app-toast--${tone}`);
  }
  el("toast-text").textContent = message;
  wrap.classList.add("is-visible");
  clearTimeout(toastTimer);
  const ms = message.length > 50 ? 4200 : 2200;
  toastTimer = setTimeout(() => wrap.classList.remove("is-visible"), ms);
}
