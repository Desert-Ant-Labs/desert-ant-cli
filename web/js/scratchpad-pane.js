/* ============================================================================
 * Scratchpad side-pane controller for interactive HTML, SVG, and AntCanvas
 * sketches. Renders inside the shared split pane with zero-flicker persistent
 * preview across Preview/Code/Diff tabs, live theme hot-swap, PNG/SVG capture,
 * version history + Diff, runtime error recovery, and inline Save to Workspace.
 * ============================================================================ */

import { escapeHTML } from "./markdown.js";
import { buildScratchpadHtml, resolveTheme, themeToCssVars } from "../vendor/ant-canvas.esm.js";
import { computeFullLineOps, copyPlainText, formatRelativeTime, loadCanvasAssets, splitLines } from "./workspace-doc.js";

const SPARK_ICON = `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3l2.2 6.8L21 12l-6.8 2.2L12 21l-2.2-6.8L3 12l6.8-2.2L12 3z"/></svg>`;
const COPY_ICON = `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>`;
const CHECK_ICON = `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12"/></svg>`;
const MORE_ICON = `<svg width="14" height="14" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><circle cx="5" cy="12" r="1.8"/><circle cx="12" cy="12" r="1.8"/><circle cx="19" cy="12" r="1.8"/></svg>`;
const CHEVRON_DOWN = `<svg width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="6 9 12 15 18 9"/></svg>`;
const BACK_ICON = `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="15 18 9 12 15 6"/></svg>`;
const CLOSE_ICON = `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M6 6l12 12"/><path d="M18 6L6 18"/></svg>`;
const WARN_ICON = `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 8v4"/><circle cx="12" cy="16" r="0.8" fill="currentColor" stroke="none"/></svg>`;

const CANCELLED = Symbol("cancelled");

function currentThemeSpec() {
  const isDark = document.documentElement.dataset.theme === "dark";
  const palette = document.documentElement.dataset.canvasPalette || "editorial";
  const resolved = resolveTheme([{ preset: isDark ? "dark" : "paper", palette }], isDark);
  return { isDark, palette, resolved, cssVars: themeToCssVars(resolved) };
}

function downloadBlob(blob, filename) {
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

const MAX_PNG_DATA_URL_LEN = 20 * 1024 * 1024;
const ALLOWED_KINDS = new Set(["app", "html", "svg", "canvas"]);

function safeKind(raw) {
  const k = String(raw || "html").toLowerCase();
  return ALLOWED_KINDS.has(k) ? k : "html";
}

function safeVersion(raw) {
  const n = Math.trunc(Number(raw));
  return Number.isFinite(n) && n > 0 ? n : 1;
}

function randomRequestId() {
  if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
    return `sp-cap-${crypto.randomUUID()}`;
  }
  return `sp-cap-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
}

/** Decode a strictly validated `data:image/png;base64,...` string without invoking parent `fetch()`. */
function pngDataUrlToBlob(dataUrl) {
  if (typeof dataUrl !== "string" || dataUrl.length > MAX_PNG_DATA_URL_LEN) return null;
  const m = dataUrl.match(/^data:image\/png;base64,([A-Za-z0-9+/=]+)$/);
  if (!m) return null;
  try {
    const bin = atob(m[1]);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    return new Blob([bytes], { type: "image/png" });
  } catch {
    return null;
  }
}

/** Strip active scripts/event handlers/javascript: hrefs from standalone exported `.svg` downloads. */
function sanitizeExportSvg(rawSvg) {
  if (typeof rawSvg !== "string") return "";
  return rawSvg
    .replace(/<script\b[^>]*>[\s\S]*?<\/script\s*>/gi, "")
    .replace(/<script\b[^>]*\/>/gi, "")
    .replace(/<foreignObject\b[^>]*>[\s\S]*?<\/foreignObject\s*>/gi, "")
    .replace(/\s+on[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)/gi, "")
    .replace(/\s+(?:xlink:)?href\s*=\s*(?:"\s*javascript:[^"]*"|'\s*javascript:[^']*'|javascript:[^\s>]+)/gi, "");
}

function sanitizeErrorText(raw) {
  return String(raw || "Script error")
    .replace(/[\r\n\t\x00-\x1f]+/g, " ")
    .trim()
    .slice(0, 200) || "Script error";
}

export function createScratchpadController({
  onRequestRender,
  onCountChange,
  onWorkspaceSaved,
  onAskFix,
  onClose,
  onOpenFiles,
  isWorkspaceActive,
  isWorkspaceWritable,
  showToast,
} = {}) {
  const sketches = new Map(); // id -> Record
  const loadErrors = new Map(); // id -> error message
  let activeId = null;
  let subMode = "preview"; // "preview" | "code" | "diff"
  let activeIframe = null;
  let currentShell = null;
  let mountedKey = null; // "${id}@${version}|ws:${active}:${writable}"
  let lastError = null;
  let loadSeq = 0;
  let captureSeq = 0;
  let openMenuTrigger = null;
  const pendingCaptures = new Map(); // requestId -> { resolve, timer }

  function closeMenus({ returnFocus = false, includeSaveBar = false } = {}) {
    if (!currentShell) return false;
    let closedAny = false;
    currentShell.querySelectorAll(".sp-pop-menu:not([hidden])").forEach((m) => {
      m.hidden = true;
      closedAny = true;
    });
    currentShell.querySelectorAll("[data-sp-menu-toggle]").forEach((b) => {
      b.setAttribute("aria-expanded", "false");
    });
    if (includeSaveBar) {
      const saveBar = currentShell.querySelector("#sp-save-bar:not([hidden])");
      if (saveBar) saveBar.hidden = true;
    }
    if (closedAny && returnFocus && openMenuTrigger && openMenuTrigger.isConnected) {
      openMenuTrigger.focus();
    }
    if (closedAny) openMenuTrigger = null;
    return closedAny;
  }

  function hasOpenMenu() {
    return Boolean(currentShell && currentShell.querySelector(".sp-pop-menu:not([hidden])"));
  }

  function cancelPendingCaptures() {
    for (const [, req] of pendingCaptures) {
      clearTimeout(req.timer);
      req.resolve(CANCELLED);
    }
    pendingCaptures.clear();
  }

  // Controller-scoped listeners (registered once; zero leaks across re-renders).
  document.addEventListener("pointerdown", (e) => {
    if (!currentShell || !hasOpenMenu()) return;
    if (!e.target.closest(".sp-menu-wrap")) {
      closeMenus();
    }
  });

  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && currentShell && currentShell.isConnected && currentShell.offsetParent !== null) {
      const saveBar = currentShell.querySelector("#sp-save-bar:not([hidden])");
      if (saveBar) {
        e.preventDefault();
        e.stopImmediatePropagation();
        saveBar.hidden = true;
        return;
      }
      if (closeMenus({ returnFocus: true })) {
        e.preventDefault();
        e.stopImmediatePropagation();
      }
    }
  }, true);

  window.addEventListener("blur", () => {
    if (activeIframe && document.activeElement === activeIframe) {
      closeMenus();
    }
  });

  window.addEventListener("message", (ev) => {
    if (!activeIframe || ev.source !== activeIframe.contentWindow) return;
    const data = ev.data;
    if (!data || typeof data !== "object") return;

    if (data.type === "av-png" || data.type === "av-svg") {
      const req = pendingCaptures.get(data.requestId);
      if (req) {
        clearTimeout(req.timer);
        pendingCaptures.delete(data.requestId);
        req.resolve(data.type === "av-png" ? data.dataUrl : data.svg);
      }
      return;
    }

    if (data.type === "av-runtime-error") {
      lastError = {
        message: sanitizeErrorText(data.message),
        line: Math.max(0, Math.trunc(Number(data.line) || 0)),
      };
      const banner = currentShell?.querySelector("#sp-runtime-error");
      if (banner) {
        const lineNote = lastError.line > 0 ? ` (line ${lastError.line})` : "";
        const fullText = `${lastError.message}${lineNote}`;
        const msgEl = banner.querySelector(".sp-err-msg");
        if (msgEl) {
          msgEl.textContent = fullText;
          msgEl.title = fullText;
        }
        banner.hidden = false;
      }
    }
  });

  function notifyCount() {
    if (onCountChange) onCountChange(sketches.size, activeId);
  }

  function upsert(record, { activate = true } = {}) {
    if (!record || !record.id) return null;
    loadErrors.delete(record.id);
    sketches.set(record.id, record);
    if (activate) {
      activeId = record.id;
      lastError = null;
    }
    notifyCount();
    return record;
  }

  async function refreshList() {
    try {
      const resp = await fetch("/v1/scratchpad");
      if (!resp.ok) return [];
      const data = await resp.json();
      const summaries = Array.isArray(data.sketches) ? data.sketches : [];
      const nextIds = new Set(summaries.map((s) => s.id));
      for (const id of [...sketches.keys()]) {
        if (!nextIds.has(id)) {
          sketches.delete(id);
          loadErrors.delete(id);
        }
      }
      for (const s of summaries) {
        const existing = sketches.get(s.id);
        if (!existing || existing.version !== s.version) {
          sketches.set(s.id, { ...s, content: null, versions: [] });
        }
      }
      if (!activeId || !sketches.has(activeId)) {
        activeId = summaries[0]?.id || null;
      }
      notifyCount();
      return summaries;
    } catch {
      return [];
    }
  }

  async function loadRecord(id) {
    if (!id) return null;
    const existing = sketches.get(id);
    if (existing && typeof existing.content === "string") return existing;
    const reqSeq = ++loadSeq;
    try {
      const resp = await fetch(`/v1/scratchpad/${encodeURIComponent(id)}`);
      if (resp.status === 404) {
        sketches.delete(id);
        loadErrors.delete(id);
        if (activeId === id) {
          const remaining = [...sketches.values()].sort((a, b) => (b.updatedAtISO || "").localeCompare(a.updatedAtISO || ""));
          activeId = remaining[0]?.id || null;
        }
        notifyCount();
        return { notFound: true };
      }
      if (!resp.ok) {
        const err = await resp.json().catch(() => ({}));
        loadErrors.set(id, err?.error?.message || `Could not load sketch (${resp.status}).`);
        return null;
      }
      const rec = await resp.json();
      upsert(rec, { activate: false });
      if (reqSeq !== loadSeq) return rec;
      return rec;
    } catch (err) {
      loadErrors.set(id, err?.message || "Network error loading sketch.");
      return null;
    }
  }

  function requestCapture(kind) {
    return new Promise((resolve) => {
      if (!activeIframe?.contentWindow) return resolve(null);
      const requestId = randomRequestId();
      const timer = setTimeout(() => {
        pendingCaptures.delete(requestId);
        resolve(null);
      }, 4500);
      pendingCaptures.set(requestId, { resolve, timer });
      activeIframe.contentWindow.postMessage({ type: kind, requestId }, "*");
    });
  }

  function syncTheme() {
    if (!activeIframe?.contentWindow) return;
    const { isDark, palette, resolved, cssVars } = currentThemeSpec();
    activeIframe.contentWindow.postMessage(
      {
        type: "av-theme",
        isDark,
        palette,
        cssVars,
        theme: {
          isDark,
          palette,
          bg: resolved.bg,
          surface: resolved.surface,
          ink: resolved.ink,
          muted: resolved.muted,
          accent: resolved.accent,
          positive: resolved.positive,
          negative: resolved.negative,
          warning: resolved.warning,
          series: resolved.series,
        },
      },
      "*"
    );
  }

  function flashButtonCopied(btnEl, labelHtml) {
    if (!btnEl) return;
    if (btnEl._copyTimer) clearTimeout(btnEl._copyTimer);
    btnEl.innerHTML = `${CHECK_ICON}<span class="sp-copy-label">Copied</span>`;
    btnEl._copyTimer = setTimeout(() => {
      btnEl._copyTimer = null;
      if (btnEl.isConnected) btnEl.innerHTML = labelHtml;
    }, 1400);
  }

  function primaryCopyLabelHtml() {
    const text = subMode === "code" ? "Copy Code" : subMode === "diff" ? "Copy Diff" : "Copy PNG";
    return `${COPY_ICON}<span class="sp-copy-label">${text}</span>`;
  }

  async function copyPrimary(btnEl) {
    const rec = activeId ? sketches.get(activeId) : null;
    if (!rec) return;
    const restoreHtml = primaryCopyLabelHtml();

    if (subMode === "code") {
      const ok = await copyPlainText(rec.content || "");
      if (ok) flashButtonCopied(btnEl, restoreHtml);
      return;
    }
    if (subMode === "diff") {
      const ops = computeFullLineOps(rec.previousContent || "", rec.content || "");
      const text = ops
        .map((op) => `${op.type === "add" ? "+" : (op.type === "remove" || op.type === "del") ? "-" : " "} ${op.text}`)
        .join("\n");
      const ok = await copyPlainText(text);
      if (ok) flashButtonCopied(btnEl, restoreHtml);
      return;
    }

    const dataUrl = await requestCapture("av-capture-png");
    if (dataUrl === CANCELLED) return;
    const blob = pngDataUrlToBlob(dataUrl);
    if (!blob) {
      showToast?.("Could not capture PNG from preview");
      return;
    }
    try {
      if (typeof ClipboardItem !== "undefined" && navigator.clipboard?.write) {
        await navigator.clipboard.write([new ClipboardItem({ "image/png": blob })]);
        flashButtonCopied(btnEl, restoreHtml);
        return;
      }
      downloadBlob(blob, `${rec.id}.png`);
    } catch {
      downloadBlob(blob, `${rec.id}.png`);
    }
  }

  async function savePng() {
    const rec = activeId ? sketches.get(activeId) : null;
    if (!rec) return;
    const dataUrl = await requestCapture("av-capture-png");
    if (dataUrl === CANCELLED) return;
    const blob = pngDataUrlToBlob(dataUrl);
    if (!blob) {
      showToast?.("Could not capture PNG");
      return;
    }
    downloadBlob(blob, `${rec.id}.png`);
  }

  async function saveSvg() {
    const rec = activeId ? sketches.get(activeId) : null;
    if (!rec) return;
    const rawSvg = await requestCapture("av-capture-svg");
    if (rawSvg === CANCELLED) return;
    const svg = sanitizeExportSvg(typeof rawSvg === "string" && rawSvg.trim() ? rawSvg : (rec.kind === "svg" ? rec.content : ""));
    if (!svg.trim()) {
      showToast?.("No SVG element found in this sketch");
      return;
    }
    downloadBlob(new Blob([svg], { type: "image/svg+xml;charset=utf-8" }), `${rec.id}.svg`);
  }

  async function saveStandaloneHtml() {
    const rec = activeId ? sketches.get(activeId) : null;
    if (!rec || typeof rec.content !== "string") return;
    const { isDark, palette } = currentThemeSpec();
    const { bundleJs, cssText } = await loadCanvasAssets();
    const needsCanvas = rec.kind === "canvas" || rec.kind === "app" || /\bAntCanvas\b/.test(rec.content || "");
    const html = buildScratchpadHtml(
      { kind: rec.kind, title: rec.title, content: rec.content },
      {
        theme: { preset: isDark ? "dark" : "paper", palette },
        preferDark: isDark,
        bundleJs: needsCanvas ? bundleJs : "",
        cssText: needsCanvas ? cssText : "",
      }
    );
    downloadBlob(new Blob([html], { type: "text/html;charset=utf-8" }), `${rec.id}.html`);
  }

  function openSaveToWorkspaceBar() {
    const rec = activeId ? sketches.get(activeId) : null;
    const bar = currentShell?.querySelector("#sp-save-bar");
    const inp = currentShell?.querySelector("#sp-save-path");
    if (!rec || !bar || !inp) return;
    const defaultExt = rec.kind === "svg" ? "svg" : "html";
    inp.value = `${rec.id}.${defaultExt}`;
    bar.hidden = false;
    requestAnimationFrame(() => {
      inp.focus();
      const dot = inp.value.lastIndexOf(".");
      if (dot > 0) inp.setSelectionRange(0, dot);
      else inp.select();
    });
  }

  async function submitSaveToWorkspace(relPath) {
    const rec = activeId ? sketches.get(activeId) : null;
    const chosen = String(relPath || "").trim();
    if (!rec || !chosen) return;
    const { isDark, palette } = currentThemeSpec();
    const saveBtn = currentShell?.querySelector("#sp-save-submit");
    if (saveBtn) saveBtn.disabled = true;
    try {
      const resp = await fetch("/v1/scratchpad/save", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          id: rec.id,
          path: chosen,
          preset: isDark ? "dark" : "light",
          palette,
        }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        showToast?.(data?.error?.message || "Could not save sketch to folder");
        return;
      }
      const bar = currentShell?.querySelector("#sp-save-bar");
      if (bar) bar.hidden = true;
      showToast?.(`Saved ${data.path}`);
      if (onWorkspaceSaved) await onWorkspaceSaved(data.path);
    } catch (err) {
      showToast?.(err?.message || "Save failed");
    } finally {
      if (saveBtn) saveBtn.disabled = false;
    }
  }

  async function restoreVersion(version) {
    const targetId = activeId;
    if (!targetId) return;
    const cur = sketches.get(targetId);
    if (cur && cur.version === version) return;
    try {
      const resp = await fetch("/v1/scratchpad/restore", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id: targetId, version }),
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok || !data.sketch) {
        showToast?.(data?.error?.message || `Could not restore v${version}`);
        return;
      }
      const stillActive = activeId === targetId;
      upsert(data.sketch, { activate: stillActive });
      if (stillActive) {
        subMode = "preview";
        mountedKey = null;
        onRequestRender?.();
      }
    } catch (err) {
      showToast?.(err?.message || `Could not restore v${version}`);
    }
  }

  async function deleteActive() {
    if (!activeId) return;
    const target = activeId;
    const rec = sketches.get(target);
    const label = rec?.title || target;
    if (!window.confirm(`Delete sketch "${label}" and its version history?`)) return;
    try {
      const resp = await fetch(`/v1/scratchpad/${encodeURIComponent(target)}`, { method: "DELETE" });
      if (!resp.ok && resp.status !== 404) {
        const data = await resp.json().catch(() => ({}));
        showToast?.(data?.error?.message || "Could not delete sketch");
        return;
      }
    } catch (err) {
      showToast?.(err?.message || "Could not delete sketch");
      return;
    }
    cancelPendingCaptures();
    sketches.delete(target);
    loadErrors.delete(target);
    lastError = null;
    subMode = "preview";
    mountedKey = null;
    const remaining = [...sketches.values()].sort((a, b) => (b.updatedAtISO || "").localeCompare(a.updatedAtISO || ""));
    activeId = remaining[0]?.id || null;
    notifyCount();
    if (!activeId) {
      onClose?.();
    } else {
      onRequestRender?.();
    }
  }

  function renderCodeView(rec) {
    const lines = splitLines(rec.content || "");
    const rows = lines
      .map(
        (line, idx) =>
          `<div class="ws-code-row"><span class="ws-file-ln">${idx + 1}</span><span class="ws-file-code">${escapeHTML(line) || " "}</span></div>`
      )
      .join("");
    return (
      `<div class="sp-code-bar">` +
        `<span class="ws-doc-meta">${escapeHTML(rec.kind.toUpperCase())} · ${lines.length} lines · ${Math.max(1, Math.round((rec.content || "").length / 1024))} KB</span>` +
      `</div>` +
      `<div class="ws-file-view">${rows}</div>`
    );
  }

  function renderDiffView(rec) {
    const ops = computeFullLineOps(rec.previousContent || "", rec.content || "");
    const rows = ops
      .map((op) => {
        const isDel = op.type === "remove" || op.type === "del";
        const cls = op.type === "add" ? " is-add" : isDel ? " is-del" : " is-ctx";
        const sign = op.type === "add" ? "+" : isDel ? "-" : " ";
        return (
          `<div class="ws-diff-row${cls}">` +
            `<span class="ws-diff-ln">${op.oldLine ?? ""}</span>` +
            `<span class="ws-diff-ln">${op.newLine ?? ""}</span>` +
            `<span class="ws-diff-sign">${sign}</span>` +
            `<span class="ws-diff-code">${escapeHTML(op.text) || " "}</span>` +
          `</div>`
        );
      })
      .join("");
    return `<div class="ws-diff-table">${rows || '<div class="ws-pane-empty">No changes from previous version.</div>'}</div>`;
  }

  function syncSubModeDom(rec, { focusActiveTab = false } = {}) {
    if (!currentShell) return;
    const previewStage = currentShell.querySelector("#sp-preview-stage");
    const scrollStage = currentShell.querySelector("#sp-scroll-stage");
    const copyBtn = currentShell.querySelector('[data-sp-action="copy-primary"]');

    currentShell.querySelectorAll("[data-sp-submode]").forEach((btn) => {
      const active = btn.getAttribute("data-sp-submode") === subMode;
      btn.setAttribute("aria-selected", String(active));
      btn.setAttribute("tabindex", active ? "0" : "-1");
      if (active && focusActiveTab) btn.focus();
    });

    if (copyBtn && !copyBtn._copyTimer) {
      copyBtn.innerHTML = primaryCopyLabelHtml();
      copyBtn.title = subMode === "code" ? "Copy source code" : subMode === "diff" ? "Copy diff" : "Copy PNG image";
    }

    if (previewStage) {
      previewStage.classList.toggle("sp-stage-hidden", subMode !== "preview");
    }
    if (scrollStage) {
      if (subMode === "code") {
        scrollStage.innerHTML = renderCodeView(rec);
        scrollStage.hidden = false;
      } else if (subMode === "diff") {
        scrollStage.innerHTML = renderDiffView(rec);
        scrollStage.hidden = false;
      } else {
        scrollStage.hidden = true;
        scrollStage.innerHTML = "";
      }
    }
  }

  function renderInto(bodyEl, { forceReload = false } = {}) {
    if (!bodyEl) return;
    const all = [...sketches.values()].sort((a, b) => (b.updatedAtISO || "").localeCompare(a.updatedAtISO || ""));
    const hasWorkspace = Boolean(isWorkspaceActive && isWorkspaceActive());
    const writable = Boolean(isWorkspaceWritable && isWorkspaceWritable());
    const backBtnHtml = hasWorkspace
      ? `<button class="ws-back-btn sp-back-btn" type="button" data-sp-action="open-files" title="Back to files" aria-label="Back to files">${BACK_ICON}<span>Files</span></button>`
      : "";
    const closeBtnHtml = `<button class="app-modal-close ws-pane-close" type="button" data-sp-action="close" aria-label="Close scratchpad">${CLOSE_ICON}</button>`;

    if (!all.length) {
      cancelPendingCaptures();
      activeIframe = null;
      currentShell = null;
      mountedKey = null;
      bodyEl.innerHTML =
        `<div class="sp-shell">` +
          `<div class="sp-bar"><div class="sp-bar-left">${backBtnHtml}<div class="sp-title-static"><span class="sp-spark-icon">${SPARK_ICON}</span><span class="sp-title-text">Scratchpad</span></div></div><div class="sp-bar-right">${closeBtnHtml}</div></div>` +
          `<div class="ws-pane-empty">No sketches yet. Ask the assistant to draw a diagram, interactive simulator, or custom visual.</div>` +
        `</div>`;
      currentShell = bodyEl.querySelector(".sp-shell");
      bodyEl.querySelector('[data-sp-action="close"]')?.addEventListener("click", () => onClose?.());
      bodyEl.querySelector('[data-sp-action="open-files"]')?.addEventListener("click", () => onOpenFiles?.());
      return;
    }

    const rec = (activeId && sketches.get(activeId)) || all[0];
    activeId = rec.id;

    // Handle lazy-load or load-error state while preserving the top .sp-bar chrome (Close/Back/Switcher).
    if (typeof rec.content !== "string") {
      cancelPendingCaptures();
      activeIframe = null;
      mountedKey = null;
      const errText = loadErrors.get(rec.id);
      bodyEl.innerHTML =
        `<div class="sp-shell">` +
          `<div class="sp-bar"><div class="sp-bar-left">${backBtnHtml}<div class="sp-title-static"><span class="sp-spark-icon">${SPARK_ICON}</span><span class="sp-title-text">${escapeHTML(rec.title || rec.id)}</span></div></div><div class="sp-bar-right">${closeBtnHtml}</div></div>` +
          (errText
            ? `<div class="ws-pane-empty"><p>${escapeHTML(errText)}</p><button class="app-btn app-btn--outline" type="button" data-sp-retry-load>Retry</button></div>`
            : `<div class="ws-pane-empty">Loading sketch...</div>`) +
        `</div>`;
      currentShell = bodyEl.querySelector(".sp-shell");
      bodyEl.querySelector('[data-sp-action="close"]')?.addEventListener("click", () => onClose?.());
      bodyEl.querySelector('[data-sp-action="open-files"]')?.addEventListener("click", () => onOpenFiles?.());
      bodyEl.querySelector("[data-sp-retry-load]")?.addEventListener("click", () => {
        loadErrors.delete(rec.id);
        renderInto(bodyEl);
      });
      if (!errText) {
        const targetId = rec.id;
        loadRecord(targetId).then((res) => {
          if (res?.notFound) {
            showToast?.("Sketch was deleted");
          }
          onRequestRender?.();
        });
      }
      return;
    }

    const hasDiff = typeof rec.previousContent === "string" && rec.previousContent !== rec.content;
    if (subMode === "diff" && !hasDiff) subMode = "preview";

    // Zero-flicker fast path: if the same sketch version + workspace flags are already mounted,
    // keep the live iframe intact and only toggle the visible tab/overlay!
    const nextKey = `${rec.id}@${rec.version}|cnt:${all.length}|ws:${hasWorkspace ? 1 : 0}:${writable ? 1 : 0}`;
    if (!forceReload && mountedKey === nextKey && currentShell && bodyEl.contains(currentShell) && activeIframe) {
      syncSubModeDom(rec);
      return;
    }

    cancelPendingCaptures();
    activeIframe = null;
    mountedKey = nextKey;

    const versions = Array.isArray(rec.versions) ? [...rec.versions].reverse() : [];

    const switcherMenu = all.length > 1
      ? `<div class="ws-picker-popover sp-pop-menu" id="sp-switch-menu" role="listbox" aria-label="Switch sketch" hidden>` +
          `<div class="ws-picker-list">` +
            all.map((s) =>
              `<button class="ws-picker-item${s.id === rec.id ? " is-active" : ""}" type="button" role="option" aria-selected="${s.id === rec.id}" data-sp-select="${escapeHTML(s.id)}">` +
                `<span class="sp-kind-dot is-${safeKind(s.kind)}"></span>` +
                `<span class="ws-picker-item-copy">` +
                  `<span class="ws-picker-item-name">${escapeHTML(s.title || s.id)}</span>` +
                  `<span class="ws-picker-item-dir">${safeKind(s.kind)} · v${safeVersion(s.version)}</span>` +
                `</span>` +
                (s.id === rec.id ? `<span class="ws-picker-check">${CHECK_ICON}</span>` : "") +
              `</button>`
            ).join("") +
          `</div>` +
        `</div>`
      : "";

    const versionMenu = versions.length > 1
      ? `<div class="sp-menu-wrap">` +
          `<button class="sp-version-btn" type="button" data-sp-menu-toggle="sp-ver-menu" aria-controls="sp-ver-menu" aria-haspopup="listbox" aria-expanded="false" aria-label="Version ${safeVersion(rec.version)}, open version history">v${safeVersion(rec.version)}${CHEVRON_DOWN}</button>` +
          `<div class="ws-picker-popover sp-pop-menu sp-ver-menu" id="sp-ver-menu" role="listbox" aria-label="Sketch versions" hidden>` +
            `<div class="ws-picker-list">` +
              versions.map((v) => {
                const verNum = safeVersion(v.version);
                const isCur = verNum === safeVersion(rec.version);
                return (
                  `<button class="ws-picker-item${isCur ? " is-active" : ""}" type="button" role="option" aria-selected="${isCur}" data-sp-restore="${verNum}"${isCur ? " disabled" : ""}>` +
                    `<span class="ws-picker-item-copy">` +
                      `<span class="ws-picker-item-name">v${verNum} · ${escapeHTML(v.summary || "Saved")}</span>` +
                      `<span class="ws-picker-item-dir">${escapeHTML(formatRelativeTime(v.timestampISO))}</span>` +
                    `</span>` +
                    (isCur ? `<span class="ws-picker-check">${CHECK_ICON}</span>` : "") +
                  `</button>`
                );
              }).join("") +
            `</div>` +
          `</div>` +
        `</div>`
      : `<span class="sp-version-badge" aria-label="Version ${safeVersion(rec.version)}">v${safeVersion(rec.version)}</span>`;

    const overflowMenu =
      `<div class="sp-menu-wrap">` +
        `<button class="ws-doc-action sp-icon-action" type="button" data-sp-menu-toggle="sp-more-menu" aria-controls="sp-more-menu" aria-haspopup="menu" aria-expanded="false" title="More actions" aria-label="More actions">${MORE_ICON}</button>` +
        `<div class="ws-picker-popover sp-pop-menu sp-more-menu" id="sp-more-menu" role="menu" aria-label="Sketch actions" hidden>` +
          `<div class="ws-picker-list">` +
            `<button class="ws-picker-item" type="button" role="menuitem" data-sp-action="save-png"><span class="ws-picker-item-name">Save PNG</span></button>` +
            `<button class="ws-picker-item" type="button" role="menuitem" data-sp-action="save-svg"><span class="ws-picker-item-name">Save SVG</span></button>` +
            `<button class="ws-picker-item" type="button" role="menuitem" data-sp-action="save-html"><span class="ws-picker-item-name">Save Offline HTML</span></button>` +
            (writable ? `<button class="ws-picker-item" type="button" role="menuitem" data-sp-action="save-ws"><span class="ws-picker-item-name">Save to Workspace...</span></button>` : "") +
            `<div class="sp-menu-sep" role="separator"></div>` +
            `<button class="ws-picker-item" type="button" role="menuitem" data-sp-action="reload"><span class="ws-picker-item-name">Reload Preview</span></button>` +
            `<button class="ws-picker-item is-danger" type="button" role="menuitem" data-sp-action="delete"><span class="ws-picker-item-name">Delete Sketch</span></button>` +
          `</div>` +
        `</div>` +
      `</div>`;

    const tabsHtml =
      `<div class="sp-tabs" role="tablist" aria-label="Scratchpad view">` +
        `<button class="ws-mode-btn" type="button" role="tab" data-sp-submode="preview" aria-selected="${subMode === "preview"}" tabindex="${subMode === "preview" ? "0" : "-1"}">Preview</button>` +
        `<button class="ws-mode-btn" type="button" role="tab" data-sp-submode="code" aria-selected="${subMode === "code"}" tabindex="${subMode === "code" ? "0" : "-1"}">Code</button>` +
        (hasDiff ? `<button class="ws-mode-btn" type="button" role="tab" data-sp-submode="diff" aria-selected="${subMode === "diff"}" tabindex="${subMode === "diff" ? "0" : "-1"}">Diff</button>` : "") +
      `</div>`;

    const titleBtn = all.length > 1
      ? `<div class="sp-menu-wrap sp-title-wrap">` +
          `<button class="sp-title-btn" type="button" data-sp-menu-toggle="sp-switch-menu" aria-controls="sp-switch-menu" aria-haspopup="listbox" aria-expanded="false">` +
            `<span class="sp-spark-icon">${SPARK_ICON}</span>` +
            `<span class="sp-title-text">${escapeHTML(rec.title || rec.id)}</span>` +
            `${CHEVRON_DOWN}` +
          `</button>` +
          `${switcherMenu}` +
        `</div>`
      : `<div class="sp-title-static"><span class="sp-spark-icon">${SPARK_ICON}</span><span class="sp-title-text">${escapeHTML(rec.title || rec.id)}</span></div>`;

    const errFullText = lastError ? `${lastError.message}${lastError.line ? ` (line ${lastError.line})` : ""}` : "";

    bodyEl.innerHTML =
      `<div class="sp-shell">` +
        `<div class="sp-bar">` +
          `<div class="sp-bar-left">${backBtnHtml}${titleBtn}${versionMenu}</div>` +
          `<div class="sp-bar-right">` +
            `<button class="ws-doc-action sp-copy-btn" type="button" data-sp-action="copy-primary" title="Copy PNG image">${primaryCopyLabelHtml()}</button>` +
            overflowMenu +
            closeBtnHtml +
          `</div>` +
        `</div>` +
        `<form class="sp-save-bar" id="sp-save-bar" hidden>` +
          `<label class="sp-save-label" for="sp-save-path">Save as</label>` +
          `<input class="app-input sp-save-input" id="sp-save-path" type="text" autocomplete="off" spellcheck="false" placeholder="sketch.html">` +
          `<button class="app-btn ws-btn-apply sp-save-submit" id="sp-save-submit" type="submit">Save</button>` +
          `<button class="app-btn app-btn--outline sp-save-cancel" type="button" data-sp-save-cancel>Cancel</button>` +
        `</form>` +
        `<div class="sp-subbar">${tabsHtml}<span class="sp-kind-pill">${escapeHTML(rec.kind.toUpperCase())}</span></div>` +
        `<div class="sp-err-banner" id="sp-runtime-error" role="alert" ${lastError ? "" : "hidden"}>` +
          `<span class="sp-err-copy">${WARN_ICON}<span class="sp-err-msg" title="${escapeHTML(errFullText)}">${escapeHTML(errFullText)}</span></span>` +
          `<span class="sp-err-actions">` +
            `<button class="ws-doc-action sp-err-fix" type="button" data-sp-fix-error>Fix with assistant</button>` +
            `<button class="sp-err-dismiss" type="button" data-sp-dismiss-error aria-label="Dismiss error">${CLOSE_ICON}</button>` +
          `</span>` +
        `</div>` +
        `<div class="sp-stage-wrap">` +
          `<div class="sp-preview-stage" id="sp-preview-stage">` +
            `<iframe class="sp-iframe" id="sp-iframe" sandbox="allow-scripts" referrerpolicy="no-referrer" title="${escapeHTML(rec.title || "Scratchpad")}"></iframe>` +
          `</div>` +
          `<div class="sp-scroll-stage" id="sp-scroll-stage" hidden></div>` +
        `</div>` +
      `</div>`;

    const shell = bodyEl.querySelector(".sp-shell");
    currentShell = shell;
    const iframe = shell.querySelector("#sp-iframe");
    activeIframe = iframe;

    // Anti-self-navigation guard: allow only the single initial srcdoc load; tear down once on any 2nd load.
    let iframeLoads = 0;
    let navBlocked = false;
    iframe?.addEventListener("load", () => {
      if (navBlocked) return;
      iframeLoads += 1;
      if (iframeLoads > 1) {
        navBlocked = true;
        if (activeIframe === iframe) activeIframe = null;
        iframe.srcdoc = "";
        showToast?.("Blocked navigation inside offline Scratchpad");
      }
    });

    const needsCanvas = rec.kind === "canvas" || rec.kind === "app" || /\bAntCanvas\b/.test(rec.content || "");
    const mountDoc = (bundleJs) => {
      if (!iframe || iframe !== activeIframe || !iframe.isConnected) return;
      const { isDark, palette } = currentThemeSpec();
      iframe.srcdoc = buildScratchpadHtml(
        { kind: safeKind(rec.kind), title: rec.title, content: rec.content },
        {
          theme: { preset: isDark ? "dark" : "paper", palette },
          preferDark: isDark,
          bundleJs,
        }
      );
    };
    if (needsCanvas) {
      loadCanvasAssets().then(({ bundleJs }) => mountDoc(bundleJs));
    } else {
      mountDoc("");
    }

    syncSubModeDom(rec);

    // Inline Save to Workspace form handler
    const saveBar = shell.querySelector("#sp-save-bar");
    saveBar?.addEventListener("submit", (e) => {
      e.preventDefault();
      const inp = shell.querySelector("#sp-save-path");
      submitSaveToWorkspace(inp?.value || "");
    });

    // Keyboard navigation for tabs and open popovers
    shell.addEventListener("keydown", (e) => {
      const tab = e.target.closest("[data-sp-submode]");
      if (tab && (e.key === "ArrowLeft" || e.key === "ArrowRight")) {
        const tabs = [...shell.querySelectorAll("[data-sp-submode]")];
        const idx = tabs.indexOf(tab);
        if (idx >= 0 && tabs.length > 1) {
          e.preventDefault();
          const next = tabs[(idx + (e.key === "ArrowRight" ? 1 : -1) + tabs.length) % tabs.length];
          subMode = next.getAttribute("data-sp-submode") || "preview";
          syncSubModeDom(rec, { focusActiveTab: true });
        }
        return;
      }

      const menu = e.target.closest(".sp-pop-menu:not([hidden])");
      if (menu && (e.key === "ArrowDown" || e.key === "ArrowUp" || e.key === "Home" || e.key === "End")) {
        const items = [...menu.querySelectorAll("button:not([disabled])")];
        if (!items.length) return;
        e.preventDefault();
        const cur = items.indexOf(document.activeElement);
        let nextIdx = 0;
        if (e.key === "ArrowDown") nextIdx = cur < 0 ? 0 : (cur + 1) % items.length;
        else if (e.key === "ArrowUp") nextIdx = cur <= 0 ? items.length - 1 : cur - 1;
        else if (e.key === "End") nextIdx = items.length - 1;
        items[nextIdx]?.focus();
      }
    });

    shell.addEventListener("click", (e) => {
      if (e.target.closest("[data-sp-save-cancel]")) {
        if (saveBar) saveBar.hidden = true;
        return;
      }
      if (e.target.closest("[data-sp-dismiss-error]")) {
        lastError = null;
        const banner = shell.querySelector("#sp-runtime-error");
        if (banner) banner.hidden = true;
        return;
      }

      const toggleBtn = e.target.closest("[data-sp-menu-toggle]");
      if (toggleBtn) {
        e.stopPropagation();
        const id = toggleBtn.getAttribute("data-sp-menu-toggle");
        const menu = shell.querySelector(`#${id}`);
        if (!menu) return;
        const willOpen = menu.hidden;
        closeMenus();
        if (willOpen) {
          menu.hidden = false;
          toggleBtn.setAttribute("aria-expanded", "true");
          openMenuTrigger = toggleBtn;
          const focusTarget = menu.querySelector("button.is-active:not([disabled]), button:not([disabled])");
          requestAnimationFrame(() => focusTarget?.focus());
        }
        return;
      }

      const tab = e.target.closest("[data-sp-submode]");
      if (tab) {
        subMode = tab.getAttribute("data-sp-submode") || "preview";
        syncSubModeDom(rec, { focusActiveTab: true });
        return;
      }

      const selectBtn = e.target.closest("[data-sp-select]");
      if (selectBtn) {
        const nextId = selectBtn.getAttribute("data-sp-select");
        closeMenus();
        if (nextId && nextId !== activeId) {
          activeId = nextId;
          lastError = null;
          subMode = "preview";
          mountedKey = null;
          notifyCount();
          loadRecord(nextId).then((res) => {
            if (res?.notFound) showToast?.("Sketch was deleted");
            onRequestRender?.();
          });
        }
        return;
      }

      const restoreBtn = e.target.closest("[data-sp-restore]");
      if (restoreBtn && !restoreBtn.disabled) {
        const ver = parseInt(restoreBtn.getAttribute("data-sp-restore"), 10);
        closeMenus();
        if (ver > 0) restoreVersion(ver);
        return;
      }

      const fixBtn = e.target.closest("[data-sp-fix-error]");
      if (fixBtn && lastError && onAskFix) {
        onAskFix(rec, lastError);
        return;
      }

      const actionBtn = e.target.closest("[data-sp-action]");
      if (actionBtn) {
        const act = actionBtn.getAttribute("data-sp-action");
        closeMenus();
        if (act === "copy-primary") copyPrimary(actionBtn);
        else if (act === "save-png") savePng();
        else if (act === "save-svg") saveSvg();
        else if (act === "save-html") saveStandaloneHtml();
        else if (act === "save-ws") openSaveToWorkspaceBar();
        else if (act === "reload") { lastError = null; renderInto(bodyEl, { forceReload: true }); }
        else if (act === "delete") deleteActive();
        else if (act === "close") onClose?.();
        else if (act === "open-files") onOpenFiles?.();
        return;
      }

      if (!e.target.closest(".sp-menu-wrap")) closeMenus();
    });
  }

  return {
    upsert,
    refreshList,
    loadRecord,
    syncTheme,
    renderInto,
    closeMenus,
    hasOpenMenu,
    cancelPendingCaptures,
    clearTransientState: () => {
      cancelPendingCaptures();
      closeMenus({ includeSaveBar: true });
      lastError = null;
      mountedKey = null;
    },
    hasId: (id) => Boolean(id && sketches.has(id)),
    getActiveId: () => activeId,
    setActiveId: (id) => {
      if (id && id !== activeId) {
        activeId = id;
        lastError = null;
        subMode = "preview";
        mountedKey = null;
        notifyCount();
      }
    },
    count: () => sketches.size,
  };
}
