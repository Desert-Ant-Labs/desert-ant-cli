/* ============================================================================
 * Swarm-style FileBrowser view for the Web Chat Files inspector.
 * ============================================================================ */

import { escapeHTML } from "./markdown.js";
import { FILE_ICONS, fileIconMeta, splitFilePath } from "./file-icons.js";

export function renderFilesBrowserView({ bodyEl, hunkNavEl, internal, onAttachFile, isFileAttached, onFilesChanged, openFile, icons }) {
  const { CHECK_ICON, PLUS_ICON } = icons;
  if (hunkNavEl) hunkNavEl.hidden = true;
  const formatSize = (b) => (b < 1024 ? `${b} B` : `${Math.max(1, Math.round(b / 1024))} KB`);
  const fuzzyMatch = (path, query) => {
    const p = path.toLowerCase();
    if (p.includes(query)) return true;
    let qi = 0;
    for (let i = 0; i < p.length && qi < query.length; i++) {
      if (p[i] === query[qi]) qi++;
    }
    return qi === query.length;
  };
  const renderBrowserItems = () => {
    const q = internal.fileFilter.trim().toLowerCase();
    const onlyChanged = Boolean(internal.onlyChangedFiles);
    const list = internal.files.filter((f) => {
      if (onlyChanged && !f.gitStatus) return false;
      return !q || fuzzyMatch(f.path, q);
    });
    return list.length
      ? list.map((f) => {
          const active = f.path === internal.activePath ? " is-active" : "";
          const gitCls = f.gitStatus === "A" || f.gitStatus === "?"
            ? " is-git-add"
            : (f.gitStatus ? " is-git-mod" : "");
          const gitTag = f.gitStatus
            ? `<span class="ws-git-badge ws-git-badge--${f.gitStatus === "A" ? "add" : (f.gitStatus === "?" ? "untracked" : "mod")}" title="Git status: ${escapeHTML(f.gitStatus)}">${escapeHTML(f.gitStatus)}</span>`
            : "";
          const attached = Boolean(isFileAttached && isFileAttached(f.path));
          const icon = fileIconMeta(f.path, f.kind);
          const parts = splitFilePath(f.path);
          const openAttr = (f.kind === "text" || f.kind === "file")
            ? `data-ws-open-file="${escapeHTML(f.path)}"`
            : `data-ws-attach-file="${escapeHTML(f.path)}"`;
          const attachBtn = onAttachFile
            ? `<button class="ws-browser-attach${attached ? " is-attached" : ""}" type="button" data-ws-attach-file="${escapeHTML(f.path)}" title="${attached ? "Remove from chat message" : "Attach to chat message"}" aria-label="${attached ? "Remove" : "Attach"} ${escapeHTML(f.path)}">${attached ? CHECK_ICON : PLUS_ICON}</button>`
            : "";
          return (
            `<div class="ws-browser-row${active}">` +
              `<button class="ws-browser-item${active}" type="button" ${openAttr} title="${escapeHTML(f.path)}">` +
                `<span class="ws-browser-main">` +
                  `<span class="ws-file-icon ${icon.cls}">${icon.svg}</span>` +
                  `<span class="ws-browser-title-wrap">` +
                    `<span class="ws-browser-filename${gitCls}">${escapeHTML(parts.name)}</span>` +
                    (parts.dir ? `<span class="ws-browser-dir">${escapeHTML(parts.dir)}</span>` : "") +
                  `</span>` +
                `</span>` +
                `<span class="ws-browser-right">${gitTag}<span class="ws-browser-meta">${escapeHTML(formatSize(f.bytes || 0))}</span></span>` +
              `</button>` +
              attachBtn +
            `</div>`
          );
        }).join("")
      : `<div class="ws-pane-empty">${!internal.filesLoaded && !q && !onlyChanged ? "Loading files..." : (onlyChanged ? "No uncommitted changes." : (q ? "No matching files." : "No files in this folder yet."))}</div>`;
  };

  const meta = internal.workspaceMeta || {};
  const changedCount = internal.files.filter((f) => f.gitStatus).length;
  const newToggleBtn = meta.writable
    ? `<button class="ws-git-filter-btn" id="ws-newfile-toggle" type="button" aria-expanded="false">+ New</button>`
    : "";
  const countLabel = !internal.filesLoaded && internal.files.length === 0
    ? "Loading..."
    : `${internal.files.length} ${internal.files.length === 1 ? "file" : "files"}`;
  const gitBar =
    `<div class="ws-browser-gitbar">` +
      `<span class="ws-git-branch" title="Git branch">${escapeHTML(meta.gitBranch ? `${meta.gitBranch}${meta.gitAhead ? ` ↑${meta.gitAhead}` : ""}${meta.gitBehind ? ` ↓${meta.gitBehind}` : ""}` : countLabel)}</span>` +
      `<div class="ws-browser-top-actions">` +
        (changedCount > 0
          ? `<button class="ws-git-filter-btn${internal.onlyChangedFiles ? " is-active" : ""}" id="ws-git-changed-toggle" type="button" aria-pressed="${Boolean(internal.onlyChangedFiles)}">Changed (${changedCount})</button>`
          : (meta.gitBranch ? `<span class="ws-git-clean">Clean</span>` : "")) +
        newToggleBtn +
      `</div>` +
    `</div>`;

  const newFileBar = meta.writable
    ? `<form class="ws-newfile-form" id="ws-newfile-form" hidden>` +
        `<input class="app-input ws-newfile-input" id="ws-newfile-input" type="text" placeholder="New file (e.g. draft.md)" aria-label="New file name">` +
        `<button class="app-btn ws-btn-apply" type="submit">Create</button>` +
      `</form>` +
      `<div class="ws-newfile-err" id="ws-newfile-err" hidden></div>`
    : "";

  bodyEl.innerHTML =
    `<div class="ws-browser-view">` +
      `<div class="ws-browser-top">` +
        gitBar +
        `<div class="ws-search-capsule">` +
          `<span class="ws-search-icon">${FILE_ICONS.search}</span>` +
          `<input class="ws-browser-search" id="ws-browser-search" type="search" placeholder="Search files..." value="${escapeHTML(internal.fileFilter)}" aria-label="Search files">` +
        `</div>` +
        newFileBar +
      `</div>` +
      `<div class="ws-browser-list" id="ws-browser-list">${renderBrowserItems()}</div>` +
    `</div>`;

  const searchInput = bodyEl.querySelector("#ws-browser-search");
  const listEl = bodyEl.querySelector("#ws-browser-list");
  const changedToggle = bodyEl.querySelector("#ws-git-changed-toggle");
  const newToggle = bodyEl.querySelector("#ws-newfile-toggle");
  const newForm = bodyEl.querySelector("#ws-newfile-form");
  newToggle?.addEventListener("click", () => {
    if (!newForm) return;
    const open = newForm.hidden;
    newForm.hidden = !open;
    newToggle.setAttribute("aria-expanded", String(open));
    if (open) bodyEl.querySelector("#ws-newfile-input")?.focus();
  });
  changedToggle?.addEventListener("click", () => {
    internal.onlyChangedFiles = !internal.onlyChangedFiles;
    changedToggle.classList.toggle("is-active", internal.onlyChangedFiles);
    changedToggle.setAttribute("aria-pressed", String(internal.onlyChangedFiles));
    if (listEl) listEl.innerHTML = renderBrowserItems();
  });
  searchInput?.addEventListener("input", () => {
    internal.fileFilter = searchInput.value;
    if (listEl) listEl.innerHTML = renderBrowserItems();
  });

  const errEl = bodyEl.querySelector("#ws-newfile-err");
  newForm?.addEventListener("submit", async (e) => {
    e.preventDefault();
    if (errEl) { errEl.hidden = true; errEl.textContent = ""; }
    const inp = bodyEl.querySelector("#ws-newfile-input");
    let name = (inp?.value || "").trim();
    if (!name) return;
    if (!name.includes(".")) name += ".md";
    const exists = internal.files.some((f) => f.path.toLowerCase() === name.toLowerCase());
    if (exists) {
      if (errEl) {
        errEl.textContent = `"${name}" already exists. Click it below to open it.`;
        errEl.hidden = false;
      }
      return;
    }
    const isMd = /\.(md|markdown)$/i.test(name);
    const starter = isMd ? `# ${name.replace(/\.(md|markdown)$/i, "").replace(/[-_]+/g, " ")}\n\n` : "";
    try {
      const resp = await fetch("/v1/workspace/save", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ path: name, content: starter }),
      });
      if (!resp.ok) {
        const data = await resp.json().catch(() => ({}));
        if (errEl) {
          errEl.textContent = data?.error?.message || `Could not create "${name}".`;
          errEl.hidden = false;
        }
        return;
      }
      if (onFilesChanged) await onFilesChanged();
      await openFile(name, { preferredMode: "edit", focusLine: isMd ? 3 : 1 });
    } catch (err) {
      if (errEl) {
        errEl.textContent = err?.message || `Could not create "${name}".`;
        errEl.hidden = false;
      }
    }
  });
}
