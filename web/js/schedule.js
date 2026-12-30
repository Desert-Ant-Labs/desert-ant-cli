/* ============================================================================
 * Scheduled Local Tasks (Schedule / Cron) modal controller.
 * ============================================================================ */

import { escapeHTML } from "./markdown.js";
import { el, state, showToast, openDialogClean } from "./state.js";

export function createScheduleController({ modelDisplayName }) {
  // --- Scheduled Local Tasks (Cron UI) ---

  let cronPollTimer = null;
  let cronCanManage = true;

  function initCronUI() {
    const modal = el("cron-modal");
    const btn = el("cron-btn");
    if (!modal || !btn) return;

    btn.addEventListener("click", openCronModal);
    el("cron-close")?.addEventListener("click", closeCronModal);
    modal.addEventListener("close", () => {
      if (cronPollTimer) {
        clearInterval(cronPollTimer);
        cronPollTimer = null;
      }
    });
    modal.addEventListener("click", (e) => {
      if (e.target === modal) closeCronModal();
    });

    el("cron-presets")?.addEventListener("click", (e) => {
      const pill = e.target.closest("[data-cron-preset]");
      if (!pill) return;
      const val = pill.dataset.cronPreset || "";
      const inp = el("cron-schedule-input");
      if (inp) inp.value = val;
      for (const p of el("cron-presets").querySelectorAll("[data-cron-preset]")) {
        p.setAttribute("aria-pressed", String(p === pill));
      }
    });

    el("cron-schedule-input")?.addEventListener("input", () => {
      const val = (el("cron-schedule-input")?.value || "").trim().toLowerCase();
      for (const p of el("cron-presets")?.querySelectorAll("[data-cron-preset]") || []) {
        p.setAttribute("aria-pressed", String((p.dataset.cronPreset || "").toLowerCase() === val));
      }
    });

    el("cron-create-form")?.addEventListener("submit", async (e) => {
      e.preventDefault();
      const errEl = el("cron-form-err");
      if (errEl) { errEl.hidden = true; errEl.textContent = ""; }
      const schedule = (el("cron-schedule-input")?.value || "").trim();
      const prompt = (el("cron-prompt-input")?.value || "").trim();
      const name = (el("cron-name-input")?.value || "").trim();
      if (!schedule || !prompt) return;
      const submitBtn = el("cron-submit-btn");
      if (submitBtn) submitBtn.disabled = true;
      try {
        const resp = await fetch("/v1/cron", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            schedule,
            prompt,
            name: name || null,
            model: state.activeModel,
            edition: state.activeEdition,
            dir: state.workspace?.active ? state.workspace.path : null,
            readOnly: true,
            tools: true,
          }),
        });
        const data = await resp.json().catch(() => ({}));
        if (!resp.ok) {
          if (errEl) {
            errEl.textContent = data?.error?.message || "Could not create schedule.";
            errEl.hidden = false;
          }
          return;
        }
        if (el("cron-prompt-input")) el("cron-prompt-input").value = "";
        if (el("cron-name-input")) el("cron-name-input").value = "";
        showToast(`Scheduled "${data.name || schedule}"`);
        await refreshCronList();
      } catch (err) {
        if (errEl) {
          errEl.textContent = err?.message || "Failed to save schedule.";
          errEl.hidden = false;
        }
      } finally {
        if (submitBtn) submitBtn.disabled = false;
      }
    });

    el("cron-list")?.addEventListener("click", async (e) => {
      const actBtn = e.target.closest("[data-cron-act]");
      if (!actBtn) return;
      const id = actBtn.dataset.cronId;
      const act = actBtn.dataset.cronAct;
      if (!id || !act) return;
      actBtn.disabled = true;
      try {
        if (act === "run") {
          const resp = await fetch(`/v1/cron/${encodeURIComponent(id)}/run`, { method: "POST" });
          if (resp.ok) showToast("Started scheduled task");
          else {
            const d = await resp.json().catch(() => ({}));
            showToast(d?.error?.message || "Could not start task");
          }
        } else if (act === "cancel") {
          const resp = await fetch(`/v1/cron/${encodeURIComponent(id)}/cancel`, { method: "POST" });
          if (resp.ok) showToast("Cancelled running task");
        } else if (act === "pause" || act === "resume") {
          const resp = await fetch(`/v1/cron/${encodeURIComponent(id)}/toggle`, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ enabled: act === "resume" }),
          });
          if (resp.ok) showToast(act === "resume" ? "Resumed schedule" : "Paused schedule");
        } else if (act === "delete") {
          const resp = await fetch(`/v1/cron/${encodeURIComponent(id)}/delete`, { method: "POST" });
          if (resp.ok) showToast("Removed schedule");
        }
        await refreshCronList();
      } finally {
        actBtn.disabled = false;
      }
    });

    // Initial lightweight fetch to show count badge on toolbar.
    void refreshCronList();
  }

  function openCronModal() {
    const modal = el("cron-modal");
    if (!modal) return;
    const hint = el("cron-context-hint");
    if (hint) {
      const model = modelDisplayName(state.activeModel);
      const folder = state.workspace?.active ? ` in ${state.workspace.displayName} (read-only)` : "";
      hint.textContent = `Uses ${model}${folder}. Runs locally, even when closed.`;
    }
    if (!modal.open) openDialogClean(modal);
    void refreshCronList();
    if (cronPollTimer) clearInterval(cronPollTimer);
    cronPollTimer = setInterval(() => {
      if (modal.open) void refreshCronList();
    }, 2500);
  }

  function closeCronModal() {
    const modal = el("cron-modal");
    if (modal?.open) modal.close();
  }

  async function refreshCronList() {
    try {
      const resp = await fetch("/v1/cron");
      if (!resp.ok) return;
      const data = await resp.json();
      cronCanManage = Boolean(data.canManage);
      const items = Array.isArray(data.jobs) ? data.jobs : [];
      const activeCount = items.filter((it) => it.job?.enabled || it.running).length;
      const anyRunning = items.some((it) => it.running);

      const badge = el("cron-btn-count");
      const btn = el("cron-btn");
      if (badge) {
        badge.textContent = String(activeCount);
        badge.hidden = activeCount === 0;
      }
      if (btn) {
        btn.classList.toggle("is-cron-running", anyRunning);
      }

      const createForm = el("cron-create-form");
      if (createForm) createForm.hidden = !cronCanManage;

      const listEl = el("cron-list");
      if (!listEl) return;
      if (!items.length) {
        const emptyHTML = `<div class="cron-empty">No scheduled tasks yet. Tip: use <code>da cron</code> to schedule from your terminal.</div>`;
        if (listEl.dataset.lastHtml !== emptyHTML) {
          listEl.innerHTML = emptyHTML;
          listEl.dataset.lastHtml = emptyHTML;
        }
        return;
      }

      const openDetailsIds = new Set();
      for (const det of listEl.querySelectorAll("details.cron-last-run[open]")) {
        if (det.dataset.cronDetailsId) openDetailsIds.add(det.dataset.cronDetailsId);
      }

      const rendered = items.map((item) => {
        const j = item.job;
        const running = Boolean(item.running);
        const statusClass = running
          ? "is-running"
          : (!j.enabled ? "is-paused" : (j.lastStatus === "error" ? "is-error" : "is-ok"));
        const statusLabel = running
          ? "Running now"
          : (!j.enabled ? "Paused" : (item.nextIn ? `Next ${item.nextIn}` : "Scheduled"));
        const actions = cronCanManage
          ? (running
              ? `<button class="app-btn ws-btn-decline cron-act-btn" type="button" data-cron-id="${escapeHTML(j.id)}" data-cron-act="cancel">Cancel</button>`
              : `<button class="app-btn app-btn--outline cron-act-btn" type="button" data-cron-id="${escapeHTML(j.id)}" data-cron-act="run">Run now</button>` +
                `<button class="app-btn app-btn--outline cron-act-btn" type="button" data-cron-id="${escapeHTML(j.id)}" data-cron-act="${j.enabled ? "pause" : "resume"}">${j.enabled ? "Pause" : "Resume"}</button>` +
                `<button class="app-btn app-btn--outline cron-act-btn" type="button" data-cron-id="${escapeHTML(j.id)}" data-cron-act="delete">Delete</button>`)
          : "";
        const isOpenAttr = openDetailsIds.has(j.id) ? " open" : "";
        const lastSummary = j.lastSummary
          ? `<details class="cron-last-run" data-cron-details-id="${escapeHTML(j.id)}"${isOpenAttr}><summary>Last run (${escapeHTML(j.lastStatus || "done")}) · ${escapeHTML(j.lastSummary.slice(0, 90))}${j.lastSummary.length > 90 ? "..." : ""}</summary><pre class="tool-pre">${escapeHTML((item.recentRuns?.[0]?.output || j.lastSummary || "").trim())}</pre></details>`
          : "";
        return (
          `<div class="cron-item ${statusClass}">` +
            `<div class="cron-item-head">` +
              `<div class="cron-item-title-row">` +
                `<span class="cron-status-dot ${statusClass}" aria-hidden="true"></span>` +
                `<strong class="cron-item-name">${escapeHTML(j.name)}</strong>` +
                `<code class="cron-item-id">${escapeHTML(j.id)}</code>` +
              `</div>` +
              `<div class="cron-item-actions">${actions}</div>` +
            `</div>` +
            `<div class="cron-item-meta">` +
              `<span>${escapeHTML(j.scheduleSummary || j.schedule)}</span>` +
              `<span>·</span>` +
              `<span>${escapeHTML(statusLabel)}</span>` +
              (j.model ? `<span>·</span><span>${escapeHTML(j.model)}</span>` : "") +
            `</div>` +
            `<p class="cron-item-prompt">${escapeHTML(j.prompt)}</p>` +
            lastSummary +
          `</div>`
        );
      }).join("");

      // Skip DOM replacement when nothing changed so open details, text selection, and focus stay stable.
      if (listEl.dataset.lastHtml !== rendered) {
        listEl.innerHTML = rendered;
        listEl.dataset.lastHtml = rendered;
      }
    } catch {}
  }

  return {
    initCronUI,
    openCronModal,
    closeCronModal,
    refreshCronList,
  };
}
