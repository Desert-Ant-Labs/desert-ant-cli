/* ============================================================================
 * Working Folder modal and local directory browser controller.
 * ============================================================================ */

import { ICONS } from "./icons.js";
import { escapeHTML } from "./markdown.js";
import { BOOT, el, state, formatFileBytes, showToast, openDialogClean } from "./state.js";

export function createWorkspaceModalController({
  closeAttachPopover,
  initTools,
  isWorkspaceFileAttached,
  refreshPermissions,
  updateWorkspacePill,
}) {
  const workspaceModalState = {
    data: null,
    dirListing: null,
    canConfigure: true,
  };

  function updateWorkspaceModalNoteForPath(rawPath) {
    const note = el("workspace-note");
    if (!note) return;
    if (!workspaceModalState.canConfigure) {
      note.textContent = "The working folder can only be changed on the machine running da serve. Pass --dir when you start it.";
      note.hidden = false;
      return;
    }
    const trimmed = String(rawPath || "").trim();
    const isHomeOrRoot = trimmed === "~" || trimmed === "/" || trimmed === "\\";
    if (isHomeOrRoot && el("workspace-writable-check")?.checked) {
      note.textContent = "Writes are blocked on the whole home folder. Pick a subfolder, or uncheck read & write to connect read-only.";
      note.hidden = false;
    } else {
      note.hidden = true;
    }
  }

  function renderWorkspaceModalFiles() {
    const data = workspaceModalState.data;
    const filesBox = el("workspace-files-box");
    const filesList = el("workspace-files-list");
    const filesTitle = el("workspace-files-title");
    const filesMode = el("workspace-files-mode");
    if (!filesBox || !filesList) return;
    if (data && data.active) {
      filesBox.hidden = false;
      const files = Array.isArray(data.files) ? data.files : [];
      if (filesTitle) filesTitle.textContent = `${data.path || data.displayName} (${files.length} ${files.length === 1 ? "file" : "files"})`;
      if (filesMode) filesMode.textContent = data.writable ? "read & write" : "read-only";
      filesList.innerHTML = files.length
        ? files.map((f) => {
            const attached = isWorkspaceFileAttached(f.path);
            return (
              `<div class="ws-file-row" data-ws-modal-file="${escapeHTML(f.path)}" title="Click to open ${escapeHTML(f.path)}">` +
                `<span class="ws-file-row-name">${escapeHTML(f.path)}</span>` +
                `<span class="ws-file-row-right">` +
                  `<span class="composer-file-meta">${escapeHTML(formatFileBytes(f.bytes))}</span>` +
                  `<button class="ws-file-row-attach${attached ? " is-attached" : ""}" type="button" data-ws-modal-attach="${escapeHTML(f.path)}" title="${attached ? "Remove from chat" : "Attach to chat"}" aria-label="${attached ? "Remove" : "Attach"} ${escapeHTML(f.path)}">${attached ? ICONS.check : ICONS.plus}</button>` +
                `</span>` +
              `</div>`
            );
          }).join("")
        : `<div class="ws-file-empty">Folder is empty. Ask the model to save a note or drop files here.</div>`;
    } else {
      filesBox.hidden = true;
    }
  }

  function renderWorkspaceDirList() {
    const listing = workspaceModalState.dirListing;
    const listEl = el("workspace-dir-list");
    const crumbsEl = el("workspace-dir-crumbs");
    const upBtn = el("workspace-dir-up");
    if (!listing || !listEl) return;
    if (upBtn) {
      upBtn.disabled = !listing.parentPath;
      upBtn.dataset.parentPath = listing.parentPath || "";
    }
    if (crumbsEl) {
      const crumbs = Array.isArray(listing.breadcrumbs) ? listing.breadcrumbs : [];
      crumbsEl.innerHTML = crumbs.map((c, idx) => {
        const isLast = idx === crumbs.length - 1;
        const sep = idx > 0 ? `<span class="ws-dir-crumb-sep" aria-hidden="true">/</span>` : "";
        return `${sep}<button class="ws-dir-crumb${isLast ? " is-last" : ""}" type="button" data-dir-crumb="${escapeHTML(c.path)}">${escapeHTML(c.name)}</button>`;
      }).join("");
      crumbsEl.scrollLeft = crumbsEl.scrollWidth;
    }
    const q = (el("workspace-dir-filter")?.value || "").trim().toLowerCase();
    const dirs = (Array.isArray(listing.directories) ? listing.directories : []).filter((d) =>
      !q || d.name.toLowerCase().includes(q)
    );
    listEl.innerHTML = dirs.length
      ? dirs.map((d) => {
          const badges = [
            d.hasGit ? `<span class="ws-dir-badge">git</span>` : "",
            d.isCurrent ? `<span class="ws-dir-badge ws-dir-badge--current">active</span>` : "",
          ].join("");
          return (
            `<button class="ws-dir-row" type="button" data-dir-path="${escapeHTML(d.path)}">` +
              `<span class="ws-dir-row-left">${ICONS.folder}<span class="ws-dir-row-name">${escapeHTML(d.name)}</span></span>` +
              `<span class="ws-dir-row-badges">${badges}</span>` +
            `</button>`
          );
        }).join("")
      : `<div class="ws-file-empty">${q ? "No matching subfolders." : "No subfolders here."}</div>`;
  }

  async function loadWorkspaceDirBrowser(targetPath, { syncInput = false } = {}) {
    const listEl = el("workspace-dir-list");
    if (listEl && !workspaceModalState.dirListing) {
      listEl.innerHTML = `<div class="ws-file-empty">Loading folders...</div>`;
    }
    try {
      const qs = targetPath ? `?path=${encodeURIComponent(targetPath)}` : "";
      const resp = await fetch(`/v1/workspace/directories${qs}`);
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok) {
        if (listEl) listEl.innerHTML = `<div class="ws-file-empty">${escapeHTML(data?.error?.message || "Could not list folders.")}</div>`;
        return;
      }
      workspaceModalState.dirListing = data;
      const filterEl = el("workspace-dir-filter");
      if (filterEl) filterEl.value = "";
      renderWorkspaceDirList();
      if (syncInput && data.currentPath) {
        const inp = el("workspace-path-input");
        if (inp) inp.value = data.currentPath;
        updateWorkspaceModalNoteForPath(data.currentPath);
      }
    } catch {
      if (listEl) listEl.innerHTML = `<div class="ws-file-empty">Could not list folders.</div>`;
    }
  }

  function toggleWorkspaceDirBrowser(forceOpen = null) {
    const box = el("workspace-dir-browser");
    const btn = el("workspace-tree-btn");
    if (!box) return;
    const open = forceOpen !== null ? Boolean(forceOpen) : box.hidden;
    box.hidden = !open;
    if (btn) btn.setAttribute("aria-expanded", String(open));
    if (open) {
      const startPath = (el("workspace-path-input")?.value || "").trim() || "~";
      void loadWorkspaceDirBrowser(startPath, { syncInput: false });
    }
  }

  async function openWorkspaceModal() {
    closeAttachPopover();
    const modal = el("workspace-modal");
    if (!modal) return;
    openDialogClean(modal);
    try {
      const resp = await fetch("/v1/workspace");
      if (!resp.ok) throw new Error();
      const data = await resp.json();
      workspaceModalState.data = data;
      workspaceModalState.canConfigure = data.canConfigure !== false;
      updateWorkspacePill(data);
      const input = el("workspace-path-input");
      const check = el("workspace-writable-check");
      const saveBtn = el("workspace-save-btn");
      const discBtn = el("workspace-disconnect-btn");
      const browseBtn = el("workspace-browse-btn");
      const treeBtn = el("workspace-tree-btn");
      const defBtn = el("workspace-default-btn");
      const recentBox = el("workspace-recent-box");
      const recentList = el("workspace-recent-list");
      const defPath = data.defaultPath || BOOT.defaultWorkspacePath || "~/DesertAnt";
      const nativeLabel = data.nativePickerLabel || "Browse";

      if (input) {
        input.placeholder = defPath;
        input.value = data.path || defPath;
        input.disabled = data.canConfigure === false;
      }
      if (check) {
        check.checked = data.active ? Boolean(data.writable) : true;
        check.disabled = data.canConfigure === false;
        check.onchange = () => updateWorkspaceModalNoteForPath(input?.value || "");
      }
      if (saveBtn) {
        saveBtn.textContent = data.active ? "Update Folder" : "Connect Folder";
        saveBtn.disabled = data.canConfigure === false;
      }
      if (browseBtn) {
        const showNative = data.canConfigure !== false && data.canBrowseNative !== false;
        browseBtn.hidden = !showNative;
        browseBtn.disabled = !showNative;
        browseBtn.dataset.nativeLabel = nativeLabel;
        browseBtn.innerHTML = `${ICONS.folder}<span>${escapeHTML(nativeLabel)}...</span>`;
      }
      if (treeBtn) {
        const canTree = data.canConfigure !== false;
        treeBtn.hidden = !canTree;
        treeBtn.disabled = !canTree;
      }
      const recents = Array.isArray(data.recentFolders) ? data.recentFolders : [];
      const defInRecents = recents.some((r) => (r.path || "").toLowerCase() === defPath.toLowerCase());
      if (defBtn) {
        defBtn.dataset.defaultPath = defPath;
        defBtn.textContent = `Use ${defPath}`;
        defBtn.hidden = defInRecents;
        defBtn.disabled = data.canConfigure === false;
      }
      if (discBtn) discBtn.hidden = !data.active || data.canConfigure === false;
      if (recentBox && recentList) {
        if (recents.length > 0 && data.canConfigure !== false) {
          recentBox.hidden = false;
          recentList.innerHTML = recents.map((r) => {
            const cur = r.isCurrent ? " is-current" : "";
            const dot = r.isCurrent ? `<span class="ws-recent-chip-dot" aria-hidden="true"></span>` : "";
            return (
              `<button class="ws-recent-chip${cur}" type="button" data-recent-folder="${escapeHTML(r.path)}" title="${escapeHTML(r.path)}">` +
                dot +
                `<span class="ws-recent-chip-name">${escapeHTML(r.displayName)}</span>` +
                `<span class="ws-recent-chip-path">${escapeHTML(r.path)}</span>` +
              `</button>`
            );
          }).join("");
        } else {
          recentBox.hidden = true;
        }
      }
      // Auto-open the inline folder browser on hosts without a native OS dialog (remote/Tailscale/Linux).
      toggleWorkspaceDirBrowser(data.canConfigure !== false && data.canBrowseNative === false);
      updateWorkspaceModalNoteForPath(input?.value || "");
      renderWorkspaceModalFiles();
    } catch {
      // Servers without /v1/workspace keep the folder state from boot.
    }
  }

  async function browseWorkspaceFolder() {
    const browseBtn = el("workspace-browse-btn");
    const input = el("workspace-path-input");
    const nativeLabel = browseBtn?.dataset.nativeLabel || "Finder";
    if (browseBtn) {
      browseBtn.disabled = true;
      browseBtn.textContent = "Choosing...";
    }
    try {
      const resp = await fetch("/v1/workspace/browse", { method: "POST" });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok) {
        showToast(data?.error?.message || "Folder picker unavailable on this host");
        toggleWorkspaceDirBrowser(true);
        return;
      }
      if (!data.cancelled && data.path && input) {
        input.value = data.path;
        updateWorkspaceModalNoteForPath(data.path);
        if (!el("workspace-dir-browser")?.hidden) {
          void loadWorkspaceDirBrowser(data.path, { syncInput: false });
        }
        input.focus();
      }
    } catch {
      showToast("Could not open folder picker");
    } finally {
      if (browseBtn) {
        browseBtn.disabled = false;
        browseBtn.innerHTML = `${ICONS.folder}<span>${escapeHTML(nativeLabel)}...</span>`;
      }
    }
  }

  async function saveWorkspaceFromModal() {
    const fallback = BOOT.defaultWorkspacePath || "~/DesertAnt";
    const pathVal = (el("workspace-path-input")?.value || "").trim() || fallback;
    const writable = Boolean(el("workspace-writable-check")?.checked);
    try {
      const resp = await fetch("/v1/workspace", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "set", path: pathVal, writable }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        showToast(data?.error?.message || "Could not connect folder");
        return;
      }
      updateWorkspacePill(data);
      await initTools();
      void refreshPermissions();
      el("workspace-modal")?.close();
      showToast(`Working folder ready: ${data.path} (${data.writable ? "read & write" : "read-only"})`);
    } catch {
      showToast("Could not connect folder");
    }
  }

  async function clearWorkspaceFromModal() {
    try {
      const resp = await fetch("/v1/workspace", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "clear" }),
      });
      if (resp.ok) {
        updateWorkspacePill({ active: false });
        await initTools();
        void refreshPermissions();
        el("workspace-modal")?.close();
        showToast("Working folder disconnected");
      }
    } catch {
      showToast("Could not disconnect folder");
    }
  }

  return {
    updateWorkspaceModalNoteForPath,
    renderWorkspaceModalFiles,
    renderWorkspaceDirList,
    loadWorkspaceDirBrowser,
    toggleWorkspaceDirBrowser,
    openWorkspaceModal,
    browseWorkspaceFolder,
    saveWorkspaceFromModal,
    clearWorkspaceFromModal,
  };
}
