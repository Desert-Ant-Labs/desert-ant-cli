/* ============================================================================
 * Share Studio modal: PNG cards and 1.0x real-time WebM video replay.
 * ============================================================================ */

import {
  buildTimeline,
  canvasToPNGBlob,
  recordRealTimeVideo,
  renderStudioFrame,
  slugify,
} from "./studio.js";
import { el, state, showToast, openDialogClean } from "./state.js";

// --- Share Studio ----------------------------------------------------------

export function setRecordArmed(on) {
  state.recordArmed = on;
  el("record-banner").hidden = !on;
  el("record-btn").setAttribute("aria-pressed", String(on));
  if (on) {
    showToast("Send any prompt to record a 1.0x speed video");
    el("input").focus();
  }
}

export function stopStudioPreview() {
  if (state.studio.previewRAF) {
    cancelAnimationFrame(state.studio.previewRAF);
    state.studio.previewRAF = null;
  }
  if (state.studio.abortRecorder) {
    state.studio.abortRecorder.abort();
    state.studio.abortRecorder = null;
  }
  state.studio.recording = false;
}

export function openStudioModal(turn, initialMode = "card") {
  stopStudioPreview();
  state.studio.turn = turn;
  state.studio.theme = document.documentElement.dataset.theme === "dark" ? "dark" : "light";
  state.studio.mode = initialMode;
  state.studio.format = initialMode === "video" ? "landscape" : "card";
  syncStudioControls();
  renderStudioPreview();
  openDialogClean(el("studio-modal"));
  if (initialMode === "video") {
    playStudioPreview();
  }
}

function syncStudioControls() {
  const isVideo = state.studio.mode === "video";
  el("studio-tab-card").classList.toggle("is-active", !isVideo);
  el("studio-tab-card").setAttribute("aria-selected", String(!isVideo));
  el("studio-tab-video").classList.toggle("is-active", isVideo);
  el("studio-tab-video").setAttribute("aria-selected", String(isVideo));
  el("studio-actions-card").hidden = isVideo;
  el("studio-actions-video").hidden = !isVideo;

  for (const btn of el("studio-formats").querySelectorAll("[data-studio-format]")) {
    btn.setAttribute("aria-pressed", String(btn.dataset.studioFormat === state.studio.format));
  }
  for (const btn of el("studio-themes").querySelectorAll("[data-studio-theme]")) {
    btn.setAttribute("aria-pressed", String(btn.dataset.studioTheme === state.studio.theme));
  }
}

function renderStudioPreview(elapsedMs = null) {
  if (!state.studio.turn) return;
  const isVideo = state.studio.mode === "video";
  const canvas = el("studio-canvas");
  renderStudioFrame(canvas, state.studio.turn, {
    format: state.studio.format,
    theme: state.studio.theme,
    isVideo,
    elapsedMs,
    dpr: 2,
  });
  if (elapsedMs === null) {
    const tl = buildTimeline(state.studio.turn);
    const dur = (tl.totalMs / 1000).toFixed(1);
    el("studio-status").textContent = isVideo
      ? `1.0x real-time video (${dur}s) · ready to preview or record`
      : `High-DPI PNG share card · 100% rendered locally`;
  }
}

function playStudioPreview() {
  if (!state.studio.turn || state.studio.recording) return;
  stopStudioPreview();
  const canvas = el("studio-canvas");
  const timeline = buildTimeline(state.studio.turn);
  const start = performance.now();
  const tick = () => {
    const elapsed = performance.now() - start;
    renderStudioFrame(canvas, state.studio.turn, {
      format: state.studio.format,
      theme: state.studio.theme,
      isVideo: true,
      elapsedMs: elapsed,
      timeline,
      dpr: 2,
    });
    const cur = Math.min(elapsed, timeline.totalMs) / 1000;
    const tot = timeline.totalMs / 1000;
    el("studio-status").textContent = `Playing 1.0x real-time · ${cur.toFixed(1)}s / ${tot.toFixed(1)}s`;
    if (elapsed < timeline.totalMs) {
      state.studio.previewRAF = requestAnimationFrame(tick);
    } else {
      state.studio.previewRAF = null;
      el("studio-status").textContent = `1.0x real-time replay finished (${tot.toFixed(1)}s)`;
    }
  };
  state.studio.previewRAF = requestAnimationFrame(tick);
}

function triggerDownload(blob, filename) {
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 4000);
}

export function bindStudioEvents() {
  const modal = el("studio-modal");
  el("studio-close").addEventListener("click", () => {
    stopStudioPreview();
    modal.close();
  });
  modal.addEventListener("close", () => stopStudioPreview());
  modal.addEventListener("click", (e) => {
    if (e.target === modal) modal.close();
  });

  for (const tab of modal.querySelectorAll("[data-studio-mode]")) {
    tab.addEventListener("click", () => {
      if (state.studio.recording) return;
      stopStudioPreview();
      state.studio.mode = tab.dataset.studioMode;
      if (state.studio.mode === "video" && state.studio.format === "card") {
        state.studio.format = "landscape";
      } else if (state.studio.mode === "card" && state.studio.format === "landscape") {
        state.studio.format = "card";
      }
      syncStudioControls();
      renderStudioPreview();
      if (state.studio.mode === "video") playStudioPreview();
    });
  }

  el("studio-formats").addEventListener("click", (e) => {
    const btn = e.target.closest("[data-studio-format]");
    if (!btn || state.studio.recording) return;
    stopStudioPreview();
    state.studio.format = btn.dataset.studioFormat;
    syncStudioControls();
    renderStudioPreview();
  });

  el("studio-themes").addEventListener("click", (e) => {
    const btn = e.target.closest("[data-studio-theme]");
    if (!btn || state.studio.recording) return;
    stopStudioPreview();
    state.studio.theme = btn.dataset.studioTheme;
    syncStudioControls();
    renderStudioPreview();
  });

  el("studio-arm-next").addEventListener("click", () => {
    stopStudioPreview();
    modal.close();
    setRecordArmed(true);
  });

  el("studio-copy-png").addEventListener("click", async () => {
    if (!state.studio.turn) return;
    try {
      renderStudioPreview();
      if (typeof ClipboardItem !== "undefined" && navigator.clipboard?.write) {
        await navigator.clipboard.write([new ClipboardItem({ "image/png": canvasToPNGBlob(el("studio-canvas")) })]);
        showToast("Share card copied to clipboard");
      } else if (!window.isSecureContext) {
        showToast("Image copy needs HTTPS on Tailscale (da serve --tailscale-https), or use Download PNG");
      } else {
        const blob = await canvasToPNGBlob(el("studio-canvas"));
        const name = `desert-ant-${slugify(state.studio.turn.model)}-card.png`;
        triggerDownload(blob, name);
        showToast("Downloaded PNG share card");
      }
    } catch {
      showToast("Clipboard image copy unavailable; use Download PNG");
    }
  });

  el("studio-download-png").addEventListener("click", async () => {
    if (!state.studio.turn) return;
    renderStudioPreview();
    const blob = await canvasToPNGBlob(el("studio-canvas"));
    const name = `desert-ant-${slugify(state.studio.turn.model)}-${state.studio.format}.png`;
    triggerDownload(blob, name);
    showToast(`Saved ${name}`);
  });

  el("studio-preview-video").addEventListener("click", () => playStudioPreview());

  el("studio-record-video").addEventListener("click", async () => {
    if (!state.studio.turn || state.studio.recording) return;
    stopStudioPreview();
    state.studio.recording = true;
    const ctrl = new AbortController();
    state.studio.abortRecorder = ctrl;
    const btn = el("studio-record-video");
    btn.disabled = true;
    try {
      const result = await recordRealTimeVideo(el("studio-canvas"), state.studio.turn, {
        format: state.studio.format,
        theme: state.studio.theme,
        dpr: 1.5,
        signal: ctrl.signal,
        onProgress: (cur, tot) => {
          el("studio-status").textContent = `Recording 1.0x video · ${(cur / 1000).toFixed(1)}s / ${(tot / 1000).toFixed(1)}s`;
        },
      });
      if (!ctrl.signal.aborted) {
        const name = `desert-ant-${slugify(state.studio.turn.model)}-realtime.${result.ext}`;
        triggerDownload(result.blob, name);
        el("studio-status").textContent = `Saved ${name} (${Math.round(result.blob.size / 1024)} KB)`;
        showToast(`Saved ${name}`);
      }
    } catch (err) {
      el("studio-status").textContent = err?.message || "Recording failed";
      showToast(err?.message || "Could not record video");
    } finally {
      state.studio.recording = false;
      state.studio.abortRecorder = null;
      btn.disabled = false;
    }
  });
}
