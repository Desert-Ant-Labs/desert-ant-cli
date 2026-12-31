/* ============================================================================
 * Swarm-style StepsRow, ToolCard, and ScopedApproval UI builders.
 * ============================================================================ */

import { ICONS, loaderHTML } from "./icons.js";
import { escapeHTML } from "./markdown.js";
import { describeToolStep, buildCompactDiff, formatJSON } from "./tools.js";
import { state, scrollToBottom } from "./state.js";

let _getWorkspacePane = () => null;
export function bindStepsWorkspacePane(getter) {
  _getWorkspacePane = typeof getter === "function" ? getter : () => null;
}
function getWorkspacePane() {
  return _getWorkspacePane();
}

export function stepIconForTool(name) {
  const n = String(name || "").toLowerCase();
  if (n === "scratchpad") return ICONS.spark;
  if (n === "workspace_run" || n.includes("command") || n.includes("shell")) return ICONS.terminal;
  if (n.includes("edit") || n.includes("write") || n.includes("render")) return ICONS.pencil;
  if (n.includes("search") || n.includes("grep") || n.includes("find")) return ICONS.search;
  if (n.startsWith("web_") || n.includes("fetch")) return ICONS.globe;
  if (n.includes("read") || n.includes("list") || n.includes("file") || n.includes("doc")) return ICONS.file;
  return ICONS.wrench;
}

export function formatStepDuration(ms) {
  const n = Number(ms);
  if (!Number.isFinite(n) || n < 0) return "";
  if (n < 1000) return `${Math.round(n)}ms`;
  const secs = n / 1000;
  if (secs < 60) return `${secs.toFixed(1)}s`;
  const mins = Math.floor(secs / 60);
  const rem = Math.round(secs % 60);
  return `${mins}m ${String(rem).padStart(2, "0")}s`;
}

export function extractReadableToolResult(toolName, rawArgs, rawContent) {
  let argsObj = null;
  try { argsObj = typeof rawArgs === "string" ? JSON.parse(rawArgs) : rawArgs; } catch {}
  let resObj = null;
  try { resObj = typeof rawContent === "string" ? JSON.parse(rawContent) : rawContent; } catch {}

  const cmd = (resObj && typeof resObj.command === "string" ? resObj.command : null)
    || (argsObj && typeof argsObj.command === "string" ? argsObj.command : null);

  if (toolName === "workspace_run" && cmd) {
    const out = resObj && typeof resObj.output === "string"
      ? resObj.output
      : (resObj && typeof resObj.error === "string" ? resObj.error : String(rawContent || ""));
    const cleanOut = String(out || "").replace(/\r\n/g, "\n").trimEnd();
    const exitCode = resObj && typeof resObj.exitCode === "number" ? resObj.exitCode : null;
    const lastLine = cleanOut
      .split("\n")
      .map((l) => l.trim())
      .filter(Boolean)
      .slice(-1)[0] || "";
    return {
      command: cmd.trim(),
      output: cleanOut,
      exitCode,
      tailPreview: lastLine.length > 140 ? `${lastLine.slice(0, 137)}...` : lastLine,
    };
  }

  if (resObj && typeof resObj === "object") {
    if (typeof resObj.error === "string" && resObj.error.trim()) {
      return { command: null, output: resObj.error.trim(), exitCode: null, tailPreview: "" };
    }
    if (resObj.error && typeof resObj.error.message === "string" && resObj.error.message.trim()) {
      return { command: null, output: resObj.error.message.trim(), exitCode: null, tailPreview: "" };
    }
    if (typeof resObj.content === "string") {
      return { command: null, output: resObj.content.trimEnd(), exitCode: null, tailPreview: "" };
    }
    if (typeof resObj.text === "string") {
      return { command: null, output: resObj.text.trimEnd(), exitCode: null, tailPreview: "" };
    }
    if (typeof resObj.output === "string") {
      return { command: null, output: resObj.output.trimEnd(), exitCode: null, tailPreview: "" };
    }
  }
  return { command: null, output: formatJSON(rawContent), exitCode: null, tailPreview: "" };
}

export function appendToolCard(container, call) {
  const card = document.createElement("div");
  card.className = "tool-card";
  card.dataset.open = "false";
  card.dataset.toolName = call.function?.name || "";
  card.dataset.rawArgs = typeof call.function?.arguments === "string"
    ? call.function.arguments
    : JSON.stringify(call.function?.arguments || {});
  const step = describeToolStep(call);
  const doneTitle = step.target ? `${step.verb} ${step.target}` : step.verb;
  card.dataset.doneTitle = doneTitle;
  card.innerHTML =
    `<div class="tool-head-row">` +
      `<button class="tool-head" type="button" aria-expanded="false">` +
        `<span class="tool-state">${loaderHTML("chase", "loader--sm")}</span>` +
        `<span class="tool-name" title="${escapeHTML(call.function.name)}">${escapeHTML(step.activeLabel)}</span>` +
        `<span class="tool-meta"><span class="tool-time">running</span>${ICONS.chevronRight}</span>` +
      `</button>` +
    `</div>` +
    `<div class="tool-tail-preview" hidden></div>` +
    `<div class="tool-detail">` +
      `<div class="tool-diff-wrap" hidden><pre class="tool-pre tool-diff"></pre></div>` +
      `<div class="tool-cmd-wrap" hidden><pre class="tool-pre tool-cmd"></pre></div>` +
      `<div class="tool-output-wrap" hidden><pre class="tool-pre tool-output"></pre></div>` +
    `</div>`;
  const headBtn = card.querySelector(".tool-head");
  headBtn.addEventListener("click", () => {
    const next = card.dataset.open !== "true";
    card.dataset.open = String(next);
    headBtn.setAttribute("aria-expanded", String(next));
  });
  container.appendChild(card);
  return card;
}

export function updateToolCard(card, result) {
  const toolName = card.dataset.toolName || "";
  const stateEl = card.querySelector(".tool-state");
  stateEl.innerHTML = result.ok ? stepIconForTool(toolName) : ICONS.alertCircle;
  card.classList.toggle("is-error", !result.ok && !result.declined);
  const nameEl = card.querySelector(".tool-name");
  if (nameEl && card.dataset.doneTitle && result.ok) {
    nameEl.textContent = card.dataset.doneTitle;
  }
  const timeLabel = result.badgeText || formatStepDuration(result.elapsedMs);
  card.querySelector(".tool-time").textContent = timeLabel;

  const parsed = extractReadableToolResult(toolName, card.dataset.rawArgs, result.content);
  if (result.diffText) {
    const diffWrap = card.querySelector(".tool-diff-wrap");
    const diffPre = card.querySelector(".tool-diff");
    if (diffWrap && diffPre) {
      diffWrap.hidden = false;
      diffPre.innerHTML = renderDiffLinesHTML(result.diffText);
    }
  }
  if (parsed.command) {
    const cmdWrap = card.querySelector(".tool-cmd-wrap");
    const cmdPre = card.querySelector(".tool-cmd");
    if (cmdWrap && cmdPre) {
      cmdWrap.hidden = false;
      cmdPre.textContent = `$ ${parsed.command}`;
    }
  }
  if (parsed.tailPreview) {
    const prevEl = card.querySelector(".tool-tail-preview");
    if (prevEl) {
      prevEl.textContent = parsed.tailPreview;
      prevEl.hidden = false;
    }
  }
  const outWrap = card.querySelector(".tool-output-wrap");
  const outPre = card.querySelector(".tool-output");
  if (outWrap && outPre && parsed.output && !result.diffText) {
    outWrap.hidden = false;
    const suffix = parsed.exitCode && parsed.exitCode !== 0 ? `\n[exit ${parsed.exitCode}]` : "";
    outPre.textContent = parsed.output + suffix;
  }
  if (result.scratchpadId) {
    const headRow = card.querySelector(".tool-head-row");
    if (headRow && !headRow.querySelector(".tool-view-btn")) {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "tool-view-btn";
      btn.textContent = result.viewLabel || "Open";
      btn.addEventListener("click", (e) => {
        e.stopPropagation();
        getWorkspacePane()?.openScratchpad(result.scratchpadId);
      });
      headRow.appendChild(btn);
    }
  } else if (result.viewPath) {
    const headRow = card.querySelector(".tool-head-row");
    if (headRow && !headRow.querySelector(".tool-view-btn")) {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "tool-view-btn";
      btn.textContent = result.viewLabel || "Open";
      btn.addEventListener("click", (e) => {
        e.stopPropagation();
        getWorkspacePane()?.focusPath(result.viewPath, result.viewMode || null);
      });
      headRow.appendChild(btn);
    }
  }
  if (!result.ok && !result.declined) {
    card.dataset.open = "true";
    card.querySelector(".tool-head")?.setAttribute("aria-expanded", "true");
  }
}

/** Appends or updates a sleek inline Sketch Card inside an assistant turn stack. */
export function upsertSketchCard(container, beforeEl, sketch) {
  if (!container || !sketch || !sketch.id) return null;
  let card = container.querySelector(`.sp-thread-card[data-sp-card-id="${CSS.escape(sketch.id)}"]`);
  if (!card) {
    card = document.createElement("button");
    card.type = "button";
    card.className = "sp-thread-card";
    card.dataset.spCardId = sketch.id;
    card.addEventListener("click", () => {
      getWorkspacePane()?.openScratchpad(card.dataset.spCardId);
    });
    if (beforeEl && beforeEl.parentNode === container) {
      container.insertBefore(card, beforeEl);
    } else {
      container.appendChild(card);
    }
  }
  const kindLabel = String(sketch.kind || "html").toUpperCase();
  const ver = Number(sketch.version) > 0 ? `v${sketch.version}` : "v1";
  card.innerHTML =
    `<span class="sp-thread-card-icon" aria-hidden="true">${ICONS.spark}</span>` +
    `<span class="sp-thread-card-copy">` +
      `<span class="sp-thread-card-title">${escapeHTML(sketch.title || sketch.id)}</span>` +
      `<span class="sp-thread-card-meta">${escapeHTML(kindLabel)} · ${escapeHTML(ver)} · Interactive Scratchpad</span>` +
    `</span>` +
    `<span class="sp-thread-card-cta">Open ${ICONS.chevronRight}</span>`;
  return card;
}

export function renderDiffLinesHTML(diffText) {
  return String(diffText || "")
    .split("\n")
    .map((line) => {
      if (line.startsWith("+ ")) return `<span class="tool-diff-add">${escapeHTML(line)}</span>`;
      if (line.startsWith("- ")) return `<span class="tool-diff-del">${escapeHTML(line)}</span>`;
      return `<span class="tool-diff-ctx">${escapeHTML(line)}</span>`;
    })
    .join("\n");
}

export function mountInlineCommandApproval(slot, plan, onDecision) {
  if (!slot) return () => {};
  const isDanger = Boolean(plan.forcePrompt);
  const canSession = Boolean(plan.allowSessionGrant);
  const isHardForced = isDanger && !canSession;
  const titleText = plan.summary || `Run ${plan.command}`;
  const friendlyScope = String(plan.scope || "").replace(/^(?:run|shell):/i, "").trim();
  const warningText = isDanger && Array.isArray(plan.warningLines) && plan.warningLines.length
    ? plan.warningLines[0]
    : "";

  const scopeLinks = [];
  if (isDanger && canSession && friendlyScope) {
    scopeLinks.push(`<button class="approval-scope-link" type="button" data-cmd-act="allow-session" title="Run this command type without asking again in this chat">This chat</button>`);
  }
  if (!isDanger && plan.autoEditEligible && state.permissions.canConfigure && state.mode !== "auto-edit") {
    scopeLinks.push(`<button class="approval-scope-link" type="button" data-cmd-act="auto-edit" title="Run unlocked edits and safe build/test commands without asking in this chat">Auto-edit</button>`);
  }
  if (!isDanger && state.permissions.canConfigure && friendlyScope) {
    scopeLinks.push(`<button class="approval-scope-link" type="button" data-cmd-act="allow-project">This project</button>`);
  }

  const scopeRow = scopeLinks.length
    ? `<div class="approval-scopes">` +
        `<span class="approval-scopes-label">Always allow ${friendlyScope ? `"${escapeHTML(friendlyScope)}"` : ""}</span>` +
        scopeLinks.join("") +
      `</div>`
    : "";

  const box = document.createElement("div");
  box.className = `inline-approval-card${isHardForced ? " is-locked-warning" : ""}`;
  box.innerHTML =
    (isHardForced ? `<span class="approval-forced-pill">${ICONS.lock}<span>Requires confirmation</span></span>` : "") +
    `<div class="inline-approval-head">` +
      `<div class="inline-approval-copy">` +
        `<strong class="inline-approval-title">${escapeHTML(titleText)}</strong>` +
        (warningText ? `<span class="inline-approval-warn">${escapeHTML(warningText)}</span>` : "") +
      `</div>` +
    `</div>` +
    `<pre class="tool-pre inline-approval-diff"><code>$ ${escapeHTML(plan.command || "")}</code></pre>` +
    `<div class="inline-approval-actions">` +
      `<button class="app-btn ws-btn-apply" type="button" data-cmd-act="run"><span>${isHardForced ? "Run once" : "Allow"}</span></button>` +
      `<button class="app-btn app-btn--outline ws-btn-decline" type="button" data-cmd-act="decline">Decline</button>` +
    `</div>` +
    scopeRow;

  box.addEventListener("click", (e) => {
    const actBtn = e.target.closest("[data-cmd-act]");
    if (!actBtn) return;
    e.stopPropagation();
    onDecision(actBtn.dataset.cmdAct);
  });

  slot.innerHTML = "";
  slot.appendChild(box);
  slot.hidden = false;
  scrollToBottom();
  return () => {
    box.remove();
    if (!slot.childElementCount) slot.hidden = true;
  };
}

export function mountInlinePlanApproval(slot, plan, onDecision) {
  if (!slot) return () => {};
  const fileLabel = String(plan.path || "file").split("/").pop() || plan.path || "file";
  const hasLockedLines = Boolean(plan.forcePrompt && Array.isArray(plan.touchedLocks) && plan.touchedLocks.length > 0);
  const isProtected = Boolean(plan.forcePrompt && !hasLockedLines);
  const isForced = hasLockedLines || isProtected;
  const titleText = hasLockedLines
    ? `Locked lines affected in ${fileLabel}`
    : isProtected
      ? `Protected file: ${fileLabel}`
      : (plan.summary || `Edit ${fileLabel}`);
  const subText = hasLockedLines
    ? (Array.isArray(plan.warningLines) && plan.warningLines.length
      ? plan.warningLines[0]
      : "This edit changes text you locked. Confirm to override, or keep locked.")
    : isProtected
      ? (Array.isArray(plan.warningLines) && plan.warningLines.length
        ? plan.warningLines[0]
        : "This file is protected. Confirm to apply once, or decline.")
      : "";
  const diffPreview = buildCompactDiff(plan.beforeContent, plan.afterContent, 14);

  const scopeLinks = [];
  if (!isForced) {
    scopeLinks.push(`<button class="approval-scope-link" type="button" data-inline-act="allow-file">${escapeHTML(fileLabel)}</button>`);
    if (state.permissions.canConfigure && state.mode !== "auto-edit") {
      scopeLinks.push(`<button class="approval-scope-link" type="button" data-inline-act="auto-edit">Auto-edit</button>`);
    }
    if (state.permissions.canConfigure) {
      scopeLinks.push(`<button class="approval-scope-link" type="button" data-inline-act="allow-project">This project</button>`);
    }
  }
  const scopeRow = scopeLinks.length
    ? `<div class="approval-scopes"><span class="approval-scopes-label">Always allow</span>${scopeLinks.join("")}</div>`
    : "";

  const box = document.createElement("div");
  box.className = `inline-approval-card${isForced ? " is-locked-warning" : ""}`;
  box.innerHTML =
    (isForced ? `<span class="approval-forced-pill">${ICONS.lock}<span>Requires confirmation</span></span>` : "") +
    `<div class="inline-approval-head">` +
      `<div class="inline-approval-copy">` +
        `<strong class="inline-approval-title">${escapeHTML(titleText)}</strong>` +
        (subText ? `<span class="inline-approval-warn">${escapeHTML(subText)}</span>` : "") +
      `</div>` +
      `<button class="approval-scope-link" type="button" data-inline-view>Full Diff</button>` +
    `</div>` +
    (diffPreview ? `<pre class="tool-pre tool-diff inline-approval-diff">${renderDiffLinesHTML(diffPreview)}</pre>` : "") +
    `<div class="inline-approval-actions">` +
      `<button class="app-btn ws-btn-apply" type="button" data-inline-act="apply"><span>${hasLockedLines ? "Override lock once" : (isProtected ? "Edit once" : "Allow")}</span></button>` +
      `<button class="app-btn app-btn--outline ws-btn-decline" type="button" data-inline-act="decline">${hasLockedLines ? "Keep locked" : "Decline"}</button>` +
    `</div>` +
    scopeRow;

  box.addEventListener("click", (e) => {
    const viewBtn = e.target.closest("[data-inline-view]");
    if (viewBtn) {
      e.stopPropagation();
      getWorkspacePane()?.focusPath(plan.path, "diff");
      return;
    }
    const actBtn = e.target.closest("[data-inline-act]");
    if (!actBtn) return;
    e.stopPropagation();
    onDecision(actBtn.getAttribute("data-inline-act"));
  });

  slot.innerHTML = "";
  slot.appendChild(box);
  slot.hidden = false;
  scrollToBottom();

  return () => {
    box.remove();
    if (!slot.childElementCount) slot.hidden = true;
  };
}

export function askGitApprovalOnCard(card, title, detail, signal, approvalSlot = null) {
  return new Promise((resolve) => {
    if (signal?.aborted) {
      resolve("decline");
      return;
    }
    const bar = document.createElement("div");
    bar.className = approvalSlot ? "inline-approval-card" : "tool-approval-bar";
    bar.innerHTML =
      `<div class="tool-approval-copy">` +
        `<strong class="tool-approval-title">${escapeHTML(title)}</strong>` +
        `<span class="tool-approval-sub">${escapeHTML(detail)}</span>` +
      `</div>` +
      `<div class="tool-approval-actions">` +
        `<button class="app-btn ws-btn-apply" type="button" data-git-act="approve">${ICONS.check}<span>Approve</span></button>` +
        `<button class="app-btn app-btn--outline" type="button" data-git-act="decline">Decline</button>` +
      `</div>`;
    if (approvalSlot) {
      approvalSlot.innerHTML = "";
      approvalSlot.appendChild(bar);
      approvalSlot.hidden = false;
    } else {
      card.appendChild(bar);
    }
    card.classList.add("is-awaiting-approval");
    card.querySelector(".tool-time").textContent = "awaiting approval";
    scrollToBottom();

    const finish = (decision) => {
      signal?.removeEventListener("abort", onAbort);
      bar.remove();
      if (approvalSlot && !approvalSlot.childElementCount) approvalSlot.hidden = true;
      card.classList.remove("is-awaiting-approval");
      resolve(decision);
    };
    const onAbort = () => finish("decline");
    signal?.addEventListener("abort", onAbort, { once: true });
    bar.addEventListener("click", (e) => {
      const btn = e.target.closest("[data-git-act]");
      if (!btn) return;
      e.stopPropagation();
      finish(btn.getAttribute("data-git-act"));
    });
  });
}

export function askWebApprovalOnCard(card, summary, host, signal, approvalSlot = null, opts = null) {
  return new Promise((resolve) => {
    if (signal?.aborted) {
      resolve("decline");
      return;
    }
    const subtitle = opts?.subtitle || "Sends no cookies and runs no JavaScript";
    const allowHostLabel = opts?.allowHostLabel || (host ? `Allow ${host}` : "");
    const bar = document.createElement("div");
    bar.className = approvalSlot ? "inline-approval-card" : "tool-approval-bar";
    bar.innerHTML =
      `<div class="tool-approval-copy">` +
        `<strong class="tool-approval-title">${escapeHTML(summary)}</strong>` +
        `<span class="tool-approval-sub">${escapeHTML(subtitle)}</span>` +
      `</div>` +
      `<div class="tool-approval-actions">` +
        `<button class="app-btn ws-btn-apply" type="button" data-web-act="once">Allow once</button>` +
        (host ? `<button class="app-btn app-btn--outline" type="button" data-web-act="host">${escapeHTML(allowHostLabel)}</button>` : "") +
        (state.permissions.canConfigure && !state.permissions.alwaysAllowWeb ? `<button class="app-btn app-btn--outline" type="button" data-web-act="always-web">Always allow web</button>` : "") +
        `<button class="app-btn app-btn--outline" type="button" data-web-act="decline">Decline</button>` +
      `</div>`;
    if (approvalSlot) {
      approvalSlot.innerHTML = "";
      approvalSlot.appendChild(bar);
      approvalSlot.hidden = false;
    } else {
      card.appendChild(bar);
    }
    card.classList.add("is-awaiting-approval");
    card.querySelector(".tool-time").textContent = "awaiting approval";
    scrollToBottom();

    const finish = (decision) => {
      signal?.removeEventListener("abort", onAbort);
      bar.remove();
      if (approvalSlot && !approvalSlot.childElementCount) approvalSlot.hidden = true;
      card.classList.remove("is-awaiting-approval");
      resolve(decision);
    };
    const onAbort = () => finish("decline");
    signal?.addEventListener("abort", onAbort, { once: true });
    bar.addEventListener("click", (e) => {
      const btn = e.target.closest("[data-web-act]");
      if (!btn) return;
      e.stopPropagation();
      finish(btn.getAttribute("data-web-act"));
    });
  });
}
