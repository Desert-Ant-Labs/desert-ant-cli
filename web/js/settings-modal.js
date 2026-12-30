/* ============================================================================
 * Unified 4-tab Chat Settings modal: General, Permissions, Web, and Tools.
 * ============================================================================ */

import { escapeHTML } from "./markdown.js";
import { CONTEXT_PRESETS, el, state, saveSettings, showToast, openDialogClean } from "./state.js";

export function createSettingsModalController({
  getDisabledToolsSet,
  pollModelHealthOnce,
  refreshSkills,
  renderCanvasPaletteSettings,
  selectSettingsTab,
  syncModePill,
  syncOptionsPopover,
  syncThemeSettingsUI,
  syncToolsPill,
  updateSettingsToolsCount,
  getWorkspacePane,
}) {
  const workspacePaneProxy = () => getWorkspacePane();
  // --- Settings and lightbox -------------------------------------------------

  function formatContextTokens(n) {
    if (!Number.isFinite(n) || n <= 0) return "";
    if (n >= 1048576 && n % 1048576 === 0) return `${n / 1048576}M`;
    if (n >= 1024) return `${Math.round(n / 1024)}K`;
    return String(n);
  }

  function renderSettingsContextSelect() {
    const selectEl = el("set-context");
    if (!selectEl) return;
    const maxPos = Number(state.maxContextWindow) || 0;
    const active = Number(state.contextWindow) || 0;
    const currentMode = (state.contextMode || "auto").toLowerCase();
    const prevValue = selectEl.dataset.dirty === "true" ? selectEl.value : currentMode;

    const opts = [{ value: "auto", label: "Auto (recommended)" }];
    const cap = maxPos > 0 ? maxPos : Math.max(active, 131072);
    let includedMax = false;
    for (const tokens of CONTEXT_PRESETS) {
      if (tokens > cap) continue;
      const isModelMax = maxPos > 0 && tokens === maxPos;
      if (isModelMax) includedMax = true;
      const tag = isModelMax ? `${formatContextTokens(tokens)} (model max)` : formatContextTokens(tokens);
      opts.push({ value: String(tokens), label: tag });
    }
    if (maxPos > 0 && !includedMax) {
      opts.push({ value: "max", label: `${formatContextTokens(maxPos)} (model max)` });
    } else if (maxPos === 0) {
      opts.push({ value: "max", label: "Max (model limit)" });
    }

    const desired = prevValue || currentMode || "auto";
    if (desired !== "auto" && desired !== "max" && !opts.some((o) => o.value === desired)) {
      const n = Number(desired);
      const label = Number.isFinite(n) && n > 0 ? `${formatContextTokens(n)} (custom)` : desired;
      opts.push({ value: desired, label });
    }

    selectEl.innerHTML = opts
      .map((o) => `<option value="${escapeHTML(o.value)}">${escapeHTML(o.label)}</option>`)
      .join("");
    selectEl.value = opts.some((o) => o.value === desired) ? desired : "auto";
  }

  function renderSettingsContextInfo() {
    const summaryEl = el("set-context-summary");
    const noteEl = el("set-context-note");
    renderSettingsContextSelect();
    if (!summaryEl || !noteEl) return;
    const active = Number(state.contextWindow) || 0;
    const maxPos = Number(state.maxContextWindow) || 0;
    if (maxPos > active && active > 0) {
      summaryEl.textContent = `Active: ${formatContextTokens(active)} of ${formatContextTokens(maxPos)} tokens`;
    } else if (active > 0) {
      summaryEl.textContent = `Active: ${formatContextTokens(active)} tokens`;
    } else {
      summaryEl.textContent = "Active: Auto";
    }
    if (state.contextNote) {
      noteEl.textContent = state.contextNote;
      noteEl.hidden = false;
    } else {
      noteEl.textContent = "";
      noteEl.hidden = true;
    }
  }

  async function applyServerContext(nextMode) {
    const resp = await fetch("/v1/context", {
      method: "POST",
      headers: { "Content-Type": "application/json", Accept: "application/json" },
      body: JSON.stringify({ context: nextMode }),
    });
    let data = null;
    try {
      data = await resp.json();
    } catch {}
    if (!resp.ok) {
      const msg = data?.error?.message || `Could not change context window (HTTP ${resp.status})`;
      throw new Error(msg);
    }
    if (Number(data?.context_window) > 0) {
      state.contextWindow = Number(data.context_window);
    }
    state.maxContextWindow = Number(data?.max_context_window) > 0 ? Number(data.max_context_window) : state.maxContextWindow;
    state.contextNote = typeof data?.context_note === "string" && data.context_note.trim() ? data.context_note.trim() : null;
    if (typeof data?.context_mode === "string" && data.context_mode.trim()) {
      state.contextMode = data.context_mode.trim().toLowerCase();
    } else {
      state.contextMode = String(nextMode || "auto").toLowerCase();
    }
    const selectEl = el("set-context");
    if (selectEl) selectEl.dataset.dirty = "false";
    renderSettingsContextInfo();
    return data;
  }

  function attachWebSearchAuthCTA(card, isRateLimit) {
    if (!card || card.querySelector(".tool-web-auth-cta")) return;
    const bar = document.createElement("div");
    bar.className = "tool-web-auth-cta";

    const copy = document.createElement("span");
    copy.className = "tool-web-auth-copy";
    if (state.webSearchAuth && state.webSearchAuth.canConfigure === false) {
      copy.textContent = isRateLimit
        ? "Free search limit reached. Sign in to Tavily on the host machine to continue."
        : "Tavily rejected the saved sign-in. Update Tavily on the host machine.";
      bar.appendChild(copy);
      card.appendChild(bar);
      return;
    }
    copy.textContent = isRateLimit
      ? "Free search limit reached. Sign in to Tavily for 1,000 free searches a month."
      : "Tavily rejected the saved sign-in. Sign in again or update your key.";
    bar.appendChild(copy);

    const actions = document.createElement("div");
    actions.className = "tool-web-auth-actions";

    const signInBtn = document.createElement("button");
    signInBtn.type = "button";
    signInBtn.className = "app-btn ws-btn-apply";
    signInBtn.textContent = "Sign in with Tavily";
    signInBtn.addEventListener("click", (e) => {
      e.stopPropagation();
      void startTavilyOAuth();
    });
    actions.appendChild(signInBtn);

    const keyBtn = document.createElement("button");
    keyBtn.type = "button";
    keyBtn.className = "app-btn app-btn--outline";
    keyBtn.textContent = "Use API key";
    keyBtn.addEventListener("click", (e) => {
      e.stopPropagation();
      openSettingsModal();
      const details = el("set-web-key-details");
      if (details) details.open = true;
      setTimeout(() => el("set-web-key")?.focus(), 80);
    });
    actions.appendChild(keyBtn);

    bar.appendChild(actions);
    card.appendChild(bar);
  }

  async function refreshWebSearchStatus() {
    try {
      const resp = await fetch("/v1/web/search/status");
      if (!resp.ok) return null;
      const data = await resp.json();
      state.webSearchAuth = data;
      renderWebSearchSettings();
      return data;
    } catch {
      return null;
    }
  }

  function renderWebSearchSettings() {
    const statusEl = el("set-web-status");
    const subEl = el("set-web-sub");
    const oauthBtn = el("set-web-oauth-btn");
    const logoutBtn = el("set-web-logout-btn");
    const keyDetails = el("set-web-key-details");
    const helpEl = el("set-web-help");
    const st = state.webSearchAuth;
    if (!statusEl || !st) return;

    let text = "Free Tavily search";
    let sub = "No account needed. Sign in to Tavily for 1,000 free searches a month.";
    if (st.mode === "oauth") {
      text = "Signed in to Tavily";
      sub = "1,000 free searches a month, saved on this machine.";
    } else if (st.mode === "saved_key") {
      text = `Connected with Tavily key (${st.maskedKey || "tvly-..."})`;
      sub = "Saved on this machine.";
    } else if (st.mode === "env_key") {
      text = `Connected via TAVILY_API_KEY (${st.maskedKey || "tvly-..."})`;
      sub = "Set in this machine's environment.";
    }
    statusEl.textContent = text;
    statusEl.classList.toggle("is-connected", Boolean(st.configured));
    if (subEl) subEl.textContent = sub;

    const canConfigure = Boolean(st.canConfigure);
    if (oauthBtn) {
      oauthBtn.hidden = !canConfigure;
      oauthBtn.textContent = st.mode === "oauth" ? "Reconnect" : "Sign in with Tavily";
    }
    if (logoutBtn) {
      logoutBtn.hidden = !canConfigure || !(st.mode === "oauth" || st.mode === "saved_key");
    }
    if (keyDetails) {
      keyDetails.hidden = !canConfigure;
    }
    if (helpEl && !canConfigure) {
      helpEl.textContent = "Tavily sign-in can only be changed on the host machine or your own Tailscale account.";
    }
  }

  function setWebEnabled(next) {
    state.webEnabled = Boolean(next);
    if (!state.webEnabled) state.allowedWebHosts.clear();
    const webBtn = el("web-toggle-btn");
    if (webBtn) {
      webBtn.hidden = !state.webEnabled;
      webBtn.setAttribute("aria-pressed", String(state.webEnabled));
    }
    syncToolsPill();
  }

  function setWebSearchFeedback(message, kind = "", linkUrl = null) {
    const fb = el("set-web-feedback");
    if (!fb) return;
    if (!message && !linkUrl) {
      fb.hidden = true;
      fb.textContent = "";
      fb.className = "web-search-feedback";
      return;
    }
    fb.className = `web-search-feedback${kind ? ` is-${kind}` : ""}`;
    fb.textContent = "";
    if (message) {
      fb.appendChild(document.createTextNode(message));
    }
    if (linkUrl) {
      if (message) fb.appendChild(document.createTextNode(" "));
      const a = document.createElement("a");
      a.href = linkUrl;
      a.target = "_blank";
      a.rel = "noopener noreferrer";
      a.textContent = "Open Tavily sign-in";
      fb.appendChild(a);
    }
    fb.hidden = false;
  }

  async function startTavilyOAuth() {
    const oauthBtn = el("set-web-oauth-btn");
    if (oauthBtn) {
      oauthBtn.disabled = true;
      oauthBtn.textContent = "Opening Tavily...";
    }
    setWebSearchFeedback("Starting Tavily sign-in...");
    // Open synchronously inside the click gesture so Safari/Firefox do not block the popup.
    const popup = window.open("", "da-tavily-oauth", "width=560,height=720");
    try {
      const resp = await fetch("/v1/web/search/oauth/start", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: "{}",
      });
      const data = await resp.json();
      if (!resp.ok || !data.authUrl) {
        throw new Error(data?.error?.message || data?.error || "Could not start Tavily sign-in.");
      }
      state.tavilyOAuthPending = true;
      state.tavilyOAuthStartedAt = Date.now();
      if (popup && !popup.closed) {
        popup.location.href = data.authUrl;
        setWebSearchFeedback("Finish signing in to Tavily in the opened window.");
        showToast("Finish signing in to Tavily in the opened window");
      } else {
        setWebSearchFeedback("Popup blocked by browser.", "", data.authUrl);
        showToast("Open Tavily sign-in from Settings");
      }
    } catch (err) {
      if (popup && !popup.closed) popup.close();
      const msg = err?.message || "Could not start Tavily sign-in.";
      setWebSearchFeedback(msg, "error");
      showToast(msg);
    } finally {
      if (oauthBtn) {
        oauthBtn.disabled = false;
        renderWebSearchSettings();
      }
    }
  }

  async function saveTavilyKeyFromSettings(explicitKey = null) {
    const input = el("set-web-key");
    const saveBtn = el("set-web-key-save");
    const rawKey = (explicitKey != null ? String(explicitKey) : (input?.value || "")).trim();
    if (!rawKey) {
      setWebSearchFeedback("Paste a Tavily API key starting with tvly-.", "error");
      showToast("Paste a Tavily API key starting with tvly-");
      input?.focus();
      return false;
    }
    if (saveBtn) saveBtn.disabled = true;
    try {
      const resp = await fetch("/v1/web/search/key", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "save", key: rawKey }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        throw new Error(data?.error?.message || data?.error || "Could not save Tavily key.");
      }
      if (input) input.value = "";
      state.webSearchAuth = data;
      setWebEnabled(true);
      renderWebSearchSettings();
      setWebSearchFeedback("Saved Tavily API key.", "ok");
      showToast("Saved Tavily API key");
      return true;
    } catch (err) {
      const msg = err?.message || "Could not save Tavily key.";
      setWebSearchFeedback(msg, "error");
      showToast(msg);
      return false;
    } finally {
      if (saveBtn) saveBtn.disabled = false;
    }
  }

  async function clearTavilyCredentials() {
    try {
      const resp = await fetch("/v1/web/search/key", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "clear" }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        throw new Error(data?.error?.message || data?.error || "Could not remove saved Tavily credentials.");
      }
      state.webSearchAuth = data;
      renderWebSearchSettings();
      setWebSearchFeedback("Removed saved Tavily credentials. Using free search without an account.", "ok");
      showToast("Removed saved Tavily credentials");
    } catch (err) {
      const msg = err?.message || "Could not remove saved Tavily credentials.";
      setWebSearchFeedback(msg, "error");
      showToast(msg);
    }
  }

  function simpleGlobMatch(pat, txt) {
    if (!pat || pat.length > 256) return false;
    const pLen = pat.length;
    const tLen = txt.length;
    const memo = new Int8Array((pLen + 1) * (tLen + 1));
    function dp(pi, ti) {
      const idx = pi * (tLen + 1) + ti;
      if (memo[idx] !== 0) return memo[idx] === 2;
      let ok = false;
      if (pi === pLen) {
        ok = ti === tLen;
      } else if (pat[pi] === "*") {
        for (let k = ti; k <= tLen; k++) {
          if (dp(pi + 1, k)) { ok = true; break; }
        }
      } else if (pat[pi] === "?") {
        ok = ti < tLen && dp(pi + 1, ti + 1);
      } else {
        ok = ti < tLen && pat[pi] === txt[ti] && dp(pi + 1, ti + 1);
      }
      memo[idx] = ok ? 2 : 1;
      return ok;
    }
    return dp(0, 0);
  }

  function matchesProjectWebRule(host) {
    const cleanHost = String(host || "").trim().toLowerCase();
    if (!cleanHost) return false;
    const rules = Array.isArray(state.permissions?.rules) ? state.permissions.rules : [];
    for (const r of rules) {
      if (r.kind !== "network") continue;
      const p = String(r.pattern || "").trim().toLowerCase();
      if (!p) continue;
      if (p === "*" || p === "**" || p === cleanHost) return true;
      if (p.startsWith("*.")) {
        const dom = p.slice(2);
        if (cleanHost === dom || cleanHost.endsWith("." + dom)) return true;
      }
      if (p.includes("*") || p.includes("?")) {
        if (simpleGlobMatch(p, cleanHost)) return true;
      }
    }
    return false;
  }

  function setPermissionsFeedback(message, kind = "") {
    const fb = el("set-perms-feedback");
    if (!fb) return;
    fb.className = "web-search-feedback" + (kind ? ` is-${kind}` : "");
    fb.textContent = message || "";
    fb.hidden = !message;
  }

  function renderPermissionsUI() {
    const p = state.permissions || {};
    const isAuto = Boolean(p.workspaceActive && p.workspaceWritable && p.autoEdit);
    if (!state.modeUserSet) {
      state.mode = isAuto ? "auto-edit" : "ask";
    } else if (!p.workspaceWritable && state.mode === "auto-edit") {
      state.mode = "ask";
    }
    syncModePill();
    const webAlwaysCb = el("set-web-always");
    if (webAlwaysCb) {
      webAlwaysCb.checked = Boolean(p.alwaysAllowWeb);
      webAlwaysCb.disabled = !p.canConfigure;
    }
    const webHelp = el("set-web-help");
    if (webHelp) {
      webHelp.textContent = p.alwaysAllowWeb
        ? "Web stays off until you turn it on in chat options."
        : "Web stays off until you turn it on in chat options. You approve each request before it runs.";
    }
    const autoEditCb = el("set-auto-edit");
    const autoEditDesc = el("set-auto-edit-desc");
    const autoEditWarn = el("set-auto-edit-warning");
    const canEdit = Boolean(p.canConfigure && p.workspaceActive && p.workspaceWritable);
    if (autoEditCb) {
      autoEditCb.checked = Boolean(p.autoEdit && canEdit);
      autoEditCb.disabled = !canEdit;
    }
    if (autoEditDesc) {
      if (!p.workspaceActive) {
        autoEditDesc.textContent = "Connect a writable working folder to enable auto-edit or project allowlist rules.";
      } else if (!p.workspaceWritable) {
        autoEditDesc.textContent = `Working folder ${p.workspaceName || ""} is read-only.`;
      } else {
        autoEditDesc.textContent = `Apply edits to unlocked files in ${p.workspaceName || "the working folder"} without asking.`;
      }
    }
    if (autoEditWarn) {
      autoEditWarn.textContent = `Auto-edit is on for ${p.workspaceName || "the working folder"}. Unlocked files edit without asking. Locked lines still ask, and every edit saves a backup in History.`;
      autoEditWarn.hidden = !(p.autoEdit && canEdit);
    }
    const allowInput = el("set-allow-rule-input");
    const allowAdd = el("set-allow-rule-add");
    const canRules = Boolean(p.canConfigure && p.workspaceActive);
    if (allowInput) allowInput.disabled = !canRules;
    if (allowAdd) allowAdd.disabled = !canRules;

    const listEl = el("set-allow-rules-list");
    if (listEl) {
      const rules = Array.isArray(p.rules) ? p.rules : [];
      if (!rules.length) {
        listEl.innerHTML = `<span class="app-help">${p.workspaceActive ? "No project allowlist rules yet." : "Connect a working folder to add rules."}</span>`;
      } else {
        listEl.innerHTML = rules.map((r) => (
          `<span class="perms-rule-chip">` +
            `<span>${escapeHTML(r.display || r.pattern)}</span>` +
            (canRules ? `<button class="perms-rule-remove" type="button" data-remove-rule="${escapeHTML(r.display || r.pattern)}" aria-label="Remove rule">&times;</button>` : "") +
          `</span>`
        )).join("");
      }
    }

    const protInput = el("set-protected-input");
    const protAdd = el("set-protected-add");
    if (protInput) protInput.disabled = !canRules;
    if (protAdd) protAdd.disabled = !canRules;
    const protListEl = el("set-protected-list");
    const protectedPaths = Array.isArray(p.protectedPaths) ? p.protectedPaths : [];
    if (protListEl) {
      if (!protectedPaths.length) {
        protListEl.innerHTML = `<span class="app-help">${p.workspaceActive ? "No custom protected paths yet." : "Connect a working folder to protect specific files or folders."}</span>`;
      } else {
        protListEl.innerHTML = protectedPaths.map((pat) => (
          `<span class="perms-rule-chip is-protected">` +
            `<span>${escapeHTML(pat)}</span>` +
            (canRules ? `<button class="perms-rule-remove" type="button" data-remove-protected="${escapeHTML(pat)}" aria-label="Remove protected path">&times;</button>` : "") +
          `</span>`
        )).join("");
      }
    }
    workspacePaneProxy()?.setProtectionState?.({
      canConfigure: canRules,
      protectedPaths,
      builtInProtected: Array.isArray(p.builtInProtected) ? p.builtInProtected : [],
    });
  }

  async function refreshPermissions() {
    try {
      const resp = await fetch("/v1/permissions");
      if (!resp.ok) return null;
      const data = await resp.json();
      state.permissions = {
        canConfigure: Boolean(data.canConfigure),
        workspaceActive: Boolean(data.workspaceActive),
        workspaceName: data.workspaceName || null,
        workspaceWritable: Boolean(data.workspaceWritable),
        autoEdit: Boolean(data.autoEdit),
        alwaysAllowWeb: Boolean(data.alwaysAllowWeb),
        rules: Array.isArray(data.rules) ? data.rules : [],
        protectedPaths: Array.isArray(data.protectedPaths) ? data.protectedPaths : [],
        builtInProtected: Array.isArray(data.builtInProtected) ? data.builtInProtected : [],
      };
      if (!state.modeUserSet) {
        if (state.permissions.autoEdit && state.workspace?.writable) {
          state.mode = "auto-edit";
        } else if (state.mode === "auto-edit") {
          state.mode = "ask";
        }
        syncModePill();
      }
      renderPermissionsUI();
      return state.permissions;
    } catch {
      return null;
    }
  }

  async function updatePermissions(patch) {
    setPermissionsFeedback("");
    try {
      const resp = await fetch("/v1/permissions", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(patch),
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok) {
        const msg = data?.error?.message || `HTTP ${resp.status}`;
        setPermissionsFeedback(msg, "error");
        showToast(msg);
        renderPermissionsUI();
        return false;
      }
      state.permissions = {
        canConfigure: Boolean(data.canConfigure),
        workspaceActive: Boolean(data.workspaceActive),
        workspaceName: data.workspaceName || null,
        workspaceWritable: Boolean(data.workspaceWritable),
        autoEdit: Boolean(data.autoEdit),
        alwaysAllowWeb: Boolean(data.alwaysAllowWeb),
        rules: Array.isArray(data.rules) ? data.rules : [],
        protectedPaths: Array.isArray(data.protectedPaths) ? data.protectedPaths : [],
        builtInProtected: Array.isArray(data.builtInProtected) ? data.builtInProtected : [],
      };
      if (!state.modeUserSet) {
        if (state.permissions.autoEdit && state.workspace?.writable) {
          state.mode = "auto-edit";
        } else if (state.mode === "auto-edit") {
          state.mode = "ask";
        }
        syncModePill();
      }
      renderPermissionsUI();
      if (patch.autoEdit === true) {
        showToast("Auto-edit is on. Locked lines still ask.");
      } else if (patch.autoEdit === false) {
        showToast("Auto-edit is off.");
      } else if (patch.alwaysAllowWeb === true) {
        showToast("Web browsing set to always allow.");
      } else if (patch.alwaysAllowWeb === false) {
        showToast("Web browsing set to ask each time.");
      }
      return true;
    } catch (err) {
      const msg = err?.message || "Could not update permissions.";
      setPermissionsFeedback(msg, "error");
      renderPermissionsUI();
      return false;
    }
  }

  async function addPermissionRuleFromInput() {
    const input = el("set-allow-rule-input");
    const raw = (input?.value || "").trim();
    if (!raw) return;
    const ok = await updatePermissions({ addRule: raw });
    if (ok && input) {
      input.value = "";
      setPermissionsFeedback(`Added ${raw} to project allowlist.`, "ok");
    }
  }

  async function addProtectedPathFromInput() {
    const input = el("set-protected-input");
    const raw = (input?.value || "").trim();
    if (!raw) return;
    const ok = await updatePermissions({ addProtected: raw });
    if (ok && input) {
      input.value = "";
      setPermissionsFeedback(`Protected ${raw}. Edits will always ask first.`, "ok");
    }
  }

  function setSkillsFeedback(message, kind = "") {
    const fb = el("set-skills-feedback");
    if (!fb) return;
    fb.className = "web-search-feedback" + (kind ? ` is-${kind}` : "");
    fb.textContent = message || "";
    fb.hidden = !message;
  }

  function renderSkillsSettingsUI() {
    const listEl = el("set-skills-list");
    const detailsEl = el("set-skill-details");
    if (detailsEl) detailsEl.hidden = !state.skillsCanManage;
    if (!listEl) return;
    const skills = Array.isArray(state.skills) ? state.skills : [];
    if (!skills.length) {
      listEl.innerHTML = `<span class="app-help">No slash skills loaded.</span>`;
      return;
    }
    listEl.innerHTML = skills.map((s) => {
      const isCustom = s.source && s.source !== "built-in";
      const planBadge = s.preferredMode === "plan" ? `<span class="skills-settings-badge is-plan">Plan</span>` : "";
      const catBadge = s.category ? `<span class="skills-settings-badge">${escapeHTML(s.category)}</span>` : "";
      const srcBadge = s.source ? `<span class="skills-settings-badge">${escapeHTML(s.source)}</span>` : "";
      const delBtn = isCustom && state.skillsCanManage
        ? `<button class="app-btn app-btn--outline cron-act-btn" type="button" data-delete-skill="${escapeHTML(s.name)}">Remove</button>`
        : "";
      return (
        `<div class="skills-settings-item">` +
          `<div class="skills-settings-main">` +
            `<div class="skills-settings-head">` +
              `<span class="skills-settings-name">/${escapeHTML(s.name)}</span>` +
              `${catBadge}${srcBadge}${planBadge}` +
            `</div>` +
            `<span class="skills-settings-desc">${escapeHTML(s.description || "")}</span>` +
          `</div>` +
          `${delBtn}` +
        `</div>`
      );
    }).join("");
  }

  async function saveCustomSkillFromSettings() {
    setSkillsFeedback("");
    const nameEl = el("set-skill-name");
    const descEl = el("set-skill-desc");
    const promptEl = el("set-skill-prompt");
    const planEl = el("set-skill-plan");
    const name = (nameEl?.value || "").trim().replace(/^\/+/, "");
    const description = (descEl?.value || "").trim();
    const prompt = (promptEl?.value || "").trim();
    if (!name || !prompt) {
      setSkillsFeedback("Enter both a skill name and instructions.", "error");
      return;
    }
    try {
      const resp = await fetch("/v1/skills", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          name,
          description,
          prompt,
          preferredMode: planEl?.checked ? "plan" : null,
        }),
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok) {
        setSkillsFeedback(data?.error?.message || `HTTP ${resp.status}`, "error");
        return;
      }
      state.skills = Array.isArray(data.skills) ? data.skills : state.skills;
      state.skillsCanManage = Boolean(data.canManage);
      renderSkillsSettingsUI();
      const savedName = name.toLowerCase();
      if (nameEl) nameEl.value = "";
      if (descEl) descEl.value = "";
      if (promptEl) promptEl.value = "";
      if (planEl) planEl.checked = false;
      setSkillsFeedback(`Saved /${savedName}. Type /${savedName} in chat to run it.`, "ok");
      showToast(`Saved skill /${savedName}`);
    } catch (err) {
      setSkillsFeedback(err?.message || "Could not save skill.", "error");
    }
  }

  async function deleteCustomSkillFromSettings(name) {
    if (!name) return;
    setSkillsFeedback("");
    try {
      const resp = await fetch("/v1/skills", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "delete", name }),
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok) {
        setSkillsFeedback(data?.error?.message || `HTTP ${resp.status}`, "error");
        return;
      }
      state.skills = Array.isArray(data.skills) ? data.skills : state.skills;
      state.skillsCanManage = Boolean(data.canManage);
      renderSkillsSettingsUI();
      setSkillsFeedback(`Removed /${name}.`, "ok");
      showToast(`Removed skill /${name}`);
    } catch (err) {
      setSkillsFeedback(err?.message || "Could not remove skill.", "error");
    }
  }

  function openSettingsModal(initialTab = null) {
    el("set-system").value = state.sessionSystemPrompt !== null ? state.sessionSystemPrompt : state.settings.systemPrompt;
    el("set-temp").value = String(state.settings.temperature);
    el("set-max-tokens").value = state.settings.maxTokens ? String(state.settings.maxTokens) : "";
    const webKeyInput = el("set-web-key");
    if (webKeyInput) webKeyInput.value = "";
    setWebSearchFeedback("");
    setPermissionsFeedback("");
    setSkillsFeedback("");
    selectSettingsTab(typeof initialTab === "string" ? initialTab : (state.settingsTab || "general"));
    syncThemeSettingsUI();
    syncOptionsPopover();
    renderSkillsSettingsUI();
    renderCanvasPaletteSettings();
    const ctxSelect = el("set-context");
    if (ctxSelect) {
      ctxSelect.dataset.dirty = "false";
      ctxSelect.onchange = () => { ctxSelect.dataset.dirty = "true"; };
    }
    renderSettingsContextInfo();
    void pollModelHealthOnce();
    void refreshWebSearchStatus();
    void refreshPermissions();
    void refreshSkills();

    const disabledSet = getDisabledToolsSet();
    const list = el("settings-tools");
    list.innerHTML = state.tools.map((t) => {
      const name = t.function.name;
      const isEnabled = Boolean(state.settings.tools) && !disabledSet.has(name);
      const checked = isEnabled ? " checked" : "";
      const desc = t.function.description || "";
      return `<label class="settings-switch-row settings-tool-row">` +
        `<span class="tools-item-text">` +
          `<span class="tools-item-name">${escapeHTML(name)}</span>` +
          `<span class="tools-item-desc">${escapeHTML(desc)}</span>` +
        `</span>` +
        `<span class="settings-switch">` +
          `<input type="checkbox" value="${escapeHTML(name)}"${checked}>` +
          `<span class="settings-switch-track" aria-hidden="true"></span>` +
        `</span>` +
      `</label>`;
    }).join("");
    updateSettingsToolsCount();

    openDialogClean(el("settings-modal"));
  }

  async function saveSettingsModal() {
    const saveBtn = el("settings-save");
    const ctxSelect = el("set-context");
    const nextContextMode = ctxSelect ? ctxSelect.value : state.contextMode;
    const contextChanged = Boolean(ctxSelect) && nextContextMode !== (state.contextMode || "auto");
    const pendingWebKey = (el("set-web-key")?.value || "").trim();
    if (pendingWebKey) {
      const ok = await saveTavilyKeyFromSettings(pendingWebKey);
      if (!ok) return;
    }

    state.settings.systemPrompt = el("set-system").value;
    state.sessionSystemPrompt = null;
    state.settings.temperature = Math.max(0, Math.min(2, Number(el("set-temp").value) || 0));
    const rawMax = el("set-max-tokens").value.trim();
    if (!rawMax) {
      state.settings.maxTokens = null;
    } else {
      const parsedMax = Math.floor(Number(rawMax));
      state.settings.maxTokens = Number.isFinite(parsedMax) && parsedMax > 0 ? Math.max(64, parsedMax) : null;
    }
    state.settings.version = 4;

    const checked = new Set();
    for (const cb of el("settings-tools").querySelectorAll("input[type=checkbox]:checked")) {
      checked.add(cb.value);
    }
    const allNames = state.tools.map((t) => t.function?.name || t.name).filter(Boolean);
    if (checked.size === 0 && allNames.length > 0) {
      state.settings.tools = false;
      state.settings.disabledTools = allNames;
    } else {
      state.settings.tools = true;
      state.settings.disabledTools = allNames.filter((n) => !checked.has(n));
    }
    saveSettings();
    syncToolsPill();

    if (contextChanged) {
      if (saveBtn) {
        saveBtn.disabled = true;
        saveBtn.textContent = "Applying...";
      }
      try {
        await applyServerContext(nextContextMode);
        el("settings-modal").close();
        showToast(`Context set to ${formatContextTokens(state.contextWindow)}`);
      } catch (err) {
        showToast(err?.message || "Could not update context window");
      } finally {
        if (saveBtn) {
          saveBtn.disabled = false;
          saveBtn.textContent = "Save";
        }
      }
      return;
    }

    el("settings-modal").close();
    showToast("Settings saved");
  }

  return {
    formatContextTokens,
    renderSettingsContextSelect,
    renderSettingsContextInfo,
    applyServerContext,
    attachWebSearchAuthCTA,
    refreshWebSearchStatus,
    renderWebSearchSettings,
    setWebEnabled,
    setWebSearchFeedback,
    startTavilyOAuth,
    saveTavilyKeyFromSettings,
    clearTavilyCredentials,
    matchesProjectWebRule,
    renderPermissionsUI,
    refreshPermissions,
    updatePermissions,
    addPermissionRuleFromInput,
    addProtectedPathFromInput,
    renderSkillsSettingsUI,
    saveCustomSkillFromSettings,
    deleteCustomSkillFromSettings,
    openSettingsModal,
    saveSettingsModal,
  };
}
