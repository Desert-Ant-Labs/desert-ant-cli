/* ============================================================================
 * Unified CLI & Web Chat Sessions modal, transcript restore, and persistence.
 * ============================================================================ */

import { ICONS } from "./icons.js";
import { escapeHTML, renderMarkdown, hydrateMarkdown } from "./markdown.js";
import { el, state, copyText, showToast, scrollToBottom, openDialogClean } from "./state.js";

export function createSessionsController({
  clearChat,
  appendUserTurn,
  applyPageTitle,
  focusComposerInput,
  updateContextMeter,
}) {
  // --- Unified CLI & Web Chat Sessions ---

  function formatRelativeTime(unixSeconds) {
    const diff = Math.max(0, Math.round(Date.now() / 1000 - Number(unixSeconds || 0)));
    if (diff < 60) return "just now";
    if (diff < 3600) return `${Math.floor(diff / 60)}m ago`;
    if (diff < 86400) return `${Math.floor(diff / 3600)}h ago`;
    if (diff < 86400 * 7) return `${Math.floor(diff / 86400)}d ago`;
    try {
      return new Date(unixSeconds * 1000).toLocaleDateString();
    } catch {
      return "";
    }
  }

  function initSessionsUI() {
    const btn = el("sessions-btn");
    const modal = el("sessions-modal");
    if (!btn || !modal) return;

    btn.addEventListener("click", () => void openSessionsModal());
    el("sessions-close")?.addEventListener("click", () => modal.close());
    modal.addEventListener("click", (e) => {
      if (e.target === modal) modal.close();
    });
    el("sessions-new-btn")?.addEventListener("click", () => {
      clearChat();
      modal.close();
      showToast("Started a new chat");
    });
    el("sessions-search")?.addEventListener("input", () => renderSessionsList());
    el("sessions-list")?.addEventListener("click", (e) => {
      const row = e.target.closest("[data-session-id]");
      if (!row) return;
      const id = row.getAttribute("data-session-id");
      if (id) void loadUnifiedSession(id);
    });

    void refreshSessions(true);
  }

  async function refreshSessions(quiet = false) {
    try {
      const resp = await fetch("/v1/sessions?limit=30");
      if (resp.status === 403) {
        state.sessionsAvailable = false;
        const btn = el("sessions-btn");
        if (btn) btn.hidden = true;
        return false;
      }
      if (!resp.ok) return false;
      const data = await resp.json();
      state.sessionsAvailable = true;
      state.sessions = Array.isArray(data.sessions) ? data.sessions : [];
      const btn = el("sessions-btn");
      if (btn) btn.hidden = false;
      if (!quiet) renderSessionsList();
      return true;
    } catch {
      return false;
    }
  }

  async function openSessionsModal() {
    const modal = el("sessions-modal");
    if (!modal) return;
    const search = el("sessions-search");
    if (search) search.value = "";
    const listEl = el("sessions-list");
    if (listEl && !state.sessions.length) {
      listEl.innerHTML = `<div class="app-help">Loading chat history...</div>`;
    }
    const ok = await refreshSessions(true);
    if (!ok && !state.sessionsAvailable) {
      showToast("Chat history is only available on the host machine or your own Tailscale account.");
      return;
    }
    renderSessionsList();
    openDialogClean(modal);
    setTimeout(() => el("sessions-search")?.focus(), 40);
  }

  function renderSessionsList() {
    const listEl = el("sessions-list");
    if (!listEl) return;
    const q = (el("sessions-search")?.value || "").trim().toLowerCase();
    const filtered = (state.sessions || []).filter((s) => {
      if (!q) return true;
      return (
        String(s.title || "").toLowerCase().includes(q) ||
        String(s.preview || "").toLowerCase().includes(q) ||
        String(s.model || "").toLowerCase().includes(q) ||
        String(s.workspaceName || "").toLowerCase().includes(q)
      );
    });
    if (!filtered.length) {
      listEl.innerHTML = `<div class="app-help">${q ? "No matching chats." : "No saved CLI or Web Chat sessions yet."}</div>`;
      return;
    }
    listEl.innerHTML = filtered.map((s) => {
      const isCurrent = state.sessionId && state.sessionId === s.id;
      const modelLabel = s.displayName || s.model || "Local model";
      const turnsLabel = `${s.turnCount} turn${s.turnCount === 1 ? "" : "s"}`;
      const wsBadge = s.workspaceName ? `<span class="skills-settings-badge">${escapeHTML(s.workspaceName)}</span>` : "";
      const curBadge = isCurrent ? `<span class="skills-settings-badge is-plan">Current</span>` : "";
      return (
        `<button class="session-row${isCurrent ? " is-current" : ""}" type="button" data-session-id="${escapeHTML(s.id)}">` +
          `<div class="session-row-top">` +
            `<span class="session-row-title">${escapeHTML(s.title || "(untitled chat)")}</span>` +
            `<span class="session-row-time">${escapeHTML(formatRelativeTime(s.updatedAt))}</span>` +
          `</div>` +
          `<div class="session-row-meta">` +
            `<span>${escapeHTML(modelLabel)}</span>` +
            `<span>·</span>` +
            `<span>${escapeHTML(turnsLabel)}</span>` +
            `${wsBadge}${curBadge}` +
          `</div>` +
          (s.preview ? `<div class="session-row-preview">${escapeHTML(s.preview)}</div>` : "") +
        `</button>`
      );
    }).join("");
  }

  function appendRestoredAssistantTurn(markdownText) {
    const turn = document.createElement("div");
    turn.className = "turn turn--assistant";
    const stack = document.createElement("div");
    stack.className = "assistant-stack";
    const prose = document.createElement("div");
    prose.className = "md";
    prose.innerHTML = renderMarkdown(markdownText || "");
    hydrateMarkdown(prose);
    stack.appendChild(prose);
    if (markdownText) {
      const foot = document.createElement("div");
      foot.className = "turn-foot";
      foot.innerHTML =
        `<span class="turn-metrics"></span>` +
        `<span class="turn-actions">` +
          `<button class="turn-action" type="button" data-copy-turn>${ICONS.copy}<span>Copy</span></button>` +
        `</span>`;
      foot.querySelector("[data-copy-turn]")?.addEventListener("click", (e) => {
        copyText(markdownText, e.currentTarget);
      });
      stack.appendChild(foot);
    }
    turn.appendChild(stack);
    el("thread").appendChild(turn);
  }

  async function loadUnifiedSession(id) {
    if (state.busy) {
      showToast("Wait for the current reply to finish before switching sessions");
      return;
    }
    const loadSeq = ++state.sessionLoadSeq;
    try {
      const resp = await fetch(`/v1/sessions/${encodeURIComponent(id)}`);
      if (loadSeq !== state.sessionLoadSeq || state.busy) return;
      if (!resp.ok) {
        const err = await resp.json().catch(() => ({}));
        showToast(err?.error?.message || "Could not load session");
        return;
      }
      const detail = await resp.json();
      if (loadSeq !== state.sessionLoadSeq || state.busy) return;

      clearChat();
      state.sessionId = detail.id;
      state.chatTitle = detail.title || null;
      state.chatTitleUpgraded = true;
      state.chatTitleExplicit = Boolean(detail.nameIsExplicit);
      state.sessionSystemPrompt = typeof detail.systemPrompt === "string" && detail.systemPrompt.trim()
        ? detail.systemPrompt
        : null;
      applyPageTitle();

      const empty = el("empty");
      if (empty) empty.hidden = true;

      if (detail.compactionSummary) {
        state.compaction.summary = detail.compactionSummary;
        state.messages.push(
          { role: "user", content: `[Earlier conversation compacted]\n\n${detail.compactionSummary}` },
          { role: "assistant", content: "Understood. I have the compacted context and will continue from here." }
        );
        const notice = document.createElement("div");
        notice.className = "turn turn--assistant";
        notice.innerHTML = `<div class="assistant-stack"><p class="app-help">Loaded compacted earlier context from this session.</p></div>`;
        el("thread").appendChild(notice);
      }

      for (const t of (detail.turns || [])) {
        if (t.user) {
          state.messages.push({ role: "user", content: t.user });
          state.lastUserDisplayText = t.user;
          appendUserTurn(t.user, []);
          const assistantBody = t.assistant || "(Tool actions completed in CLI session.)";
          state.messages.push({ role: "assistant", content: assistantBody });
          appendRestoredAssistantTurn(assistantBody);
        } else if (t.assistant) {
          state.messages.push({ role: "assistant", content: t.assistant });
          appendRestoredAssistantTurn(t.assistant);
        }
      }

      el("sessions-modal")?.close();
      updateContextMeter();
      state.pinnedToBottom = true;
      scrollToBottom(true);
      focusComposerInput();

      const notes = [];
      if (detail.workspaceName && (!state.workspace?.active || state.workspace.path !== detail.workspace)) {
        notes.push(`folder: ${detail.workspaceName}`);
      }
      if (detail.model && detail.model !== state.activeModel) {
        notes.push(`model: ${detail.displayName || detail.model}`);
      }
      const suffix = notes.length ? ` (${notes.join(", ")})` : "";
      showToast(`Resumed "${detail.title || detail.id}"${suffix}`);
    } catch {
      if (loadSeq === state.sessionLoadSeq) {
        showToast("Could not load session");
      }
    }
  }

  function persistUnifiedSessionTurn({ sessionSeq, userText, assistantText, modelMeta, usage, replaceLastTurn = false }) {
    if (state.sessionsAvailable === false) return;
    if (!userText || !assistantText) return;
    state.sessionSaveChain = state.sessionSaveChain.then(async () => {
      if (sessionSeq !== state.chatSessionSeq || state.sessionsAvailable === false) return;
      try {
        const effectiveSys = state.sessionSystemPrompt !== null
          ? state.sessionSystemPrompt
          : (state.settings?.systemPrompt || null);
        const resp = await fetch("/v1/sessions/turn", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            sessionId: state.sessionId,
            title: state.chatTitleExplicit ? (state.chatTitle || null) : null,
            userText,
            assistantText,
            model: modelMeta?.id || state.activeModel,
            displayName: modelMeta?.displayName || null,
            edition: state.activeEdition,
            contextWindow: state.contextWindow || 32768,
            systemPrompt: effectiveSys,
            toolsEnabled: Boolean(state.settings?.tools),
            webEnabled: Boolean(state.webEnabled),
            promptTokens: usage?.prompt_tokens || 0,
            completionTokens: usage?.completion_tokens || 0,
            replaceLastTurn: Boolean(replaceLastTurn),
          }),
        });
        if (resp.status === 403) {
          state.sessionsAvailable = false;
          const btn = el("sessions-btn");
          if (btn) btn.hidden = true;
          return;
        }
        if (!resp.ok) return;
        const saved = await resp.json();
        state.sessionsAvailable = true;
        const btn = el("sessions-btn");
        if (btn) btn.hidden = false;
        if (sessionSeq === state.chatSessionSeq && saved?.sessionId) {
          state.sessionId = saved.sessionId;
        }
      } catch {}
    });
  }

  return {
    initSessionsUI,
    refreshSessions,
    openSessionsModal,
    loadUnifiedSession,
    persistUnifiedSessionTurn,
  };
}
