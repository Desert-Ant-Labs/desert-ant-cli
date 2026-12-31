/* ============================================================================
 * Split-pane Document & Diff Canvas controller for Web Chat.
 *
 * Pure diff/Markdown/glob helpers live in workspace-doc.js and the Swarm
 * FileBrowser view lives in workspace-browser.js.
 * ============================================================================ */

import { renderMarkdown, escapeHTML } from "./markdown.js";
import { hydrateAll, compileDocument } from "../vendor/ant-canvas.esm.js";
import {
  isHtmlFilename,
  supportsPreview,
  loadCanvasAssets,
  buildSandboxedArtifactHtml,
  splitLines,
  parseFrontMatter,
  computeFullLineOps,
  highlightIntralinePair,
  segmentMarkdownBlocks,
  findOverlappingLock,
  isAgentsFilename,
  formatRelativeTime,
  copyPlainText,
  lineOffsetInText,
  normalizeProtectedPath,
  matchProtectedPattern,
} from "./workspace-doc.js";
import { renderFilesBrowserView as renderFilesBrowser } from "./workspace-browser.js";
import { createFilePicker, buildOutlinePopoverHTML, bindOutlinePopovers } from "./workspace-pickers.js";
import { createScratchpadController } from "./scratchpad-pane.js";

export { parseFrontMatter, computeFullLineOps, segmentMarkdownBlocks };

const LOCK_ICON_CLOSED = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="4" y="11" width="16" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/></svg>`;
const LOCK_ICON_OPEN = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="4" y="11" width="16" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 7.4-2"/></svg>`;
const EDIT_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 20h9"/><path d="M16.5 3.5a2.12 2.12 0 1 1 3 3L7 19l-4 1 1-4Z"/></svg>`;
const BACK_ICON = `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="15 18 9 12 15 6"/></svg>`;
const AGENTS_ADD_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M15 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7Z"/><path d="M14 2v4a2 2 0 0 0 2 2h4"/><path d="M9 15h6"/><path d="M12 12v6"/></svg>`;
const OUTLINE_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="8" y1="6" x2="21" y2="6"/><line x1="8" y1="12" x2="21" y2="12"/><line x1="8" y1="18" x2="21" y2="18"/><line x1="3" y1="6" x2="3.01" y2="6"/><line x1="3" y1="12" x2="3.01" y2="12"/><line x1="3" y1="18" x2="3.01" y2="18"/></svg>`;
const EYE_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7-10-7-10-7Z"/><circle cx="12" cy="12" r="3"/></svg>`;
const EYE_OFF_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9.88 9.88a3 3 0 1 0 4.24 4.24"/><path d="M10.73 5.08A10.43 10.43 0 0 1 12 5c6.5 0 10 7 10 7a13.16 13.16 0 0 1-1.67 2.68"/><path d="M6.61 6.61A13.53 13.53 0 0 0 2 12s3.5 7 10 7a9.74 9.74 0 0 0 5.39-1.61"/><line x1="2" y1="2" x2="22" y2="22"/></svg>`;
const COPY_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>`;
const CHECK_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12"/></svg>`;
const UNDO_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 7v6h6"/><path d="M21 17a9 9 0 0 0-9-9 9 9 0 0 0-6 2.3L3 13"/></svg>`;
const X_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>`;
const CHEVRON_UP_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="18 15 12 9 6 15"/></svg>`;
const CHEVRON_DOWN_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="6 9 12 15 18 9"/></svg>`;
const ATTACH_ICON = `<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 11.5l-8.5 8.5a5 5 0 0 1-7.07-7.07l9.2-9.2a3.3 3.3 0 1 1 4.67 4.67l-9.2 9.2a1.65 1.65 0 0 1-2.34-2.34L16 7"/></svg>`;
const PLUS_ICON = `<svg width="12" height="12" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>`;

export function createWorkspacePane({
  onFilesChanged,
  onToggleProtect,
  onAttachFile,
  isFileAttached,
  onScratchpadCountChange,
  onAskScratchpadFix,
  showToast,
} = {}) {
  const paneEl = document.getElementById("workspace-pane");
  const resizeEl = document.getElementById("ws-pane-resize");
  const closeBtn = document.getElementById("ws-pane-close");
  const browseFilesBtn = document.getElementById("ws-browse-files-btn");
  const folderManageBtn = document.getElementById("ws-folder-manage-btn");
  const staticTitleEl = document.getElementById("ws-pane-static-title");
  const filePickerEl = document.getElementById("ws-file-picker");
  const filePickerBtn = document.getElementById("ws-file-picker-btn");
  const filePickerIconEl = document.getElementById("ws-file-picker-icon");
  const filePickerLabelEl = document.getElementById("ws-file-picker-label");
  const filePopoverEl = document.getElementById("ws-file-popover");
  const filePopoverSearchEl = document.getElementById("ws-file-popover-search");
  const filePopoverSearchIconEl = document.getElementById("ws-file-popover-search-icon");
  const filePopoverCountEl = document.getElementById("ws-file-popover-count");
  const filePopoverChangedBtn = document.getElementById("ws-file-popover-changed");
  const filePopoverListEl = document.getElementById("ws-file-popover-list");
  const fileChevronEl = document.getElementById("ws-file-chevron");
  const attachFileBtn = document.getElementById("ws-attach-file-btn");
  const protectBtn = document.getElementById("ws-protect-btn");
  const agentsBtn = document.getElementById("ws-agents-btn");
  const headBarEl = document.getElementById("ws-pane-head-bar");
  const tabsEl = document.getElementById("ws-pane-tabs");
  const modesEl = document.getElementById("ws-pane-modes");
  const subbarEl = document.getElementById("ws-pane-subbar");
  const outlineWrapEl = document.getElementById("ws-outline-wrap");
  const statsEl = document.getElementById("ws-pane-stats");
  const hunkNavEl = document.getElementById("ws-hunk-nav");
  const hunkLabelEl = document.getElementById("ws-hunk-label");
  const hunkPrevBtn = document.getElementById("ws-hunk-prev");
  const hunkNextBtn = document.getElementById("ws-hunk-next");
  const bannerEl = document.getElementById("ws-approval-banner");
  const bannerTitleEl = document.getElementById("ws-approval-title");
  const bannerSubEl = document.getElementById("ws-approval-sub");
  const approveOnceBtn = document.getElementById("ws-approve-once");
  const approveFileBtn = document.getElementById("ws-approve-file");
  const declineBtn = document.getElementById("ws-approve-decline");
  const undoBtn = document.getElementById("ws-undo-btn");
  const dismissBannerBtn = document.getElementById("ws-banner-dismiss");
  const bodyEl = document.getElementById("ws-pane-body");
  if (browseFilesBtn) browseFilesBtn.innerHTML = `${BACK_ICON}<span>Files</span>`;
  if (attachFileBtn) attachFileBtn.innerHTML = ATTACH_ICON;
  if (fileChevronEl) fileChevronEl.innerHTML = CHEVRON_DOWN_ICON;
  if (hunkPrevBtn) hunkPrevBtn.innerHTML = CHEVRON_UP_ICON;
  if (hunkNextBtn) hunkNextBtn.innerHTML = CHEVRON_DOWN_ICON;
  if (undoBtn) undoBtn.innerHTML = `${UNDO_ICON}<span>Undo</span>`;
  if (dismissBannerBtn) dismissBannerBtn.innerHTML = `${CHECK_ICON}<span>Done</span>`;

  const internal = {
    open: false,
    files: [],
    filesLoaded: false,
    workspaceMeta: { active: false, writable: false, hasAgentsFile: false, agentsPath: null, agentsWords: 0 },
    recent: new Map(), // path -> docState
    activePath: null,
    mode: "preview", // "diff" | "preview" | "file" | "edit" | "history" | "agents-setup" | "files" | "scratchpad"
    showDiffHighlights: true,
    fileFilter: "",
    expandedFolds: new Set(),
    hunkIndices: [],
    activeHunk: 0,
    pendingResolver: null, // { planId, path, resolve }
    openRequestSeq: 0,
    fileGrants: new Set(),
    widthPx: 0,
    lastClickedSourceLine: null,
    editorDraft: "",
    editorDirty: false,
    editorFocusLine: null,
    canConfigureProtect: false,
    protectedPaths: [],
    builtInProtected: [],
  };

  const SHIELD_ICON = `<svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3l7 3v6c0 4.5-3 7.5-7 9-4-1.5-7-4.5-7-9V6l7-3z"/></svg>`;

  function setProtectionState({ canConfigure = false, protectedPaths = [], builtInProtected = [] } = {}) {
    internal.canConfigureProtect = Boolean(canConfigure);
    internal.protectedPaths = Array.isArray(protectedPaths) ? protectedPaths.slice() : [];
    internal.builtInProtected = Array.isArray(builtInProtected) ? builtInProtected.slice() : [];
    renderProtectButton();
  }

  function resolveDocProtection(docPath) {
    const normDoc = normalizeProtectedPath(docPath).toLowerCase();
    const exactMatch = internal.protectedPaths.find((r) => normalizeProtectedPath(r).toLowerCase() === normDoc) || null;
    const globMatchRule = exactMatch || internal.protectedPaths.find((r) => matchProtectedPattern(docPath, r)) || null;
    const builtInMatch = internal.builtInProtected.find((r) => matchProtectedPattern(docPath, r)) || null;
    return { exactMatch, globMatch: globMatchRule, builtInMatch };
  }

  function renderProtectButton() {
    if (!protectBtn) return;
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc || internal.mode === "files" || internal.mode === "agents-setup") {
      protectBtn.hidden = true;
      return;
    }
    const { exactMatch, globMatch: globMatchRule, builtInMatch } = resolveDocProtection(doc.path);
    const isProtected = Boolean(globMatchRule || builtInMatch);
    if (!isProtected && !internal.canConfigureProtect) {
      protectBtn.hidden = true;
      return;
    }
    const onlyBuiltIn = Boolean(builtInMatch && !globMatchRule);
    protectBtn.hidden = false;
    protectBtn.classList.toggle("is-protected", isProtected);
    protectBtn.setAttribute("aria-pressed", String(isProtected));
    protectBtn.disabled = !internal.canConfigureProtect || onlyBuiltIn;
    protectBtn.innerHTML = `${SHIELD_ICON}<span>${isProtected ? "Protected" : "Protect"}</span>`;
    protectBtn.title = onlyBuiltIn
      ? `Protected by built-in rule "${builtInMatch}" (always asks before editing)`
      : isProtected
        ? (exactMatch ? "Protected file (always asks before editing). Click to remove." : `Protected by pattern "${globMatchRule}". Manage in Settings.`)
        : "Always ask before editing this file, even in Auto-edit mode";
  }

  const scratchpad = createScratchpadController({
    onRequestRender: () => {
      if (internal.open && internal.mode === "scratchpad") render();
    },
    onCountChange: (count, activeId) => {
      if (onScratchpadCountChange) onScratchpadCountChange(count, activeId);
    },
    onWorkspaceSaved: async () => {
      if (onFilesChanged) await onFilesChanged();
    },
    onAskFix: (sketch, err) => {
      if (onAskScratchpadFix) onAskScratchpadFix(sketch, err);
    },
    onClose: () => setOpen(false),
    onOpenFiles: () => {
      if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
      internal.editorDirty = false;
      internal.mode = "files";
      render();
    },
    isWorkspaceActive: () => Boolean(internal.workspaceMeta.active),
    isWorkspaceWritable: () => Boolean(internal.workspaceMeta.active && internal.workspaceMeta.writable),
    showToast,
  });

  function syncToolbarPressed() {
    const filesBtn = document.getElementById("files-pane-btn");
    if (filesBtn) filesBtn.setAttribute("aria-pressed", String(internal.open && internal.mode !== "scratchpad"));
    const spBtn = document.getElementById("scratchpad-btn");
    if (spBtn) spBtn.setAttribute("aria-pressed", String(internal.open && internal.mode === "scratchpad"));
  }

  function setOpen(flag) {
    internal.open = Boolean(flag);
    if (!internal.open) {
      filePicker.close();
      outlinePopovers.closeAll();
      scratchpad.closeMenus({ includeSaveBar: true });
      scratchpad.cancelPendingCaptures();
    }
    if (!paneEl) return;
    paneEl.hidden = !internal.open;
    document.body.classList.toggle("has-workspace-pane", internal.open);
    if (internal.open && internal.widthPx > 0) {
      document.body.style.setProperty("--ws-pane-width", `${internal.widthPx}px`);
    } else if (!internal.open) {
      document.body.style.removeProperty("--ws-pane-width");
    }
    syncToolbarPressed();
  }

  function setWorkspaceFiles(files) {
    internal.files = Array.isArray(files) ? files : [];
    internal.filesLoaded = true;
    renderFileSelector();
    if (internal.mode === "files") {
      const searchEl = bodyEl?.querySelector("#ws-browser-search");
      const wasFocused = Boolean(searchEl && document.activeElement === searchEl);
      const selStart = wasFocused ? searchEl.selectionStart : null;
      const selEnd = wasFocused ? searchEl.selectionEnd : null;
      renderFilesBrowserView();
      if (wasFocused) {
        const nextSearch = bodyEl?.querySelector("#ws-browser-search");
        if (nextSearch) {
          nextSearch.focus();
          if (selStart !== null && selEnd !== null) {
            try { nextSearch.setSelectionRange(selStart, selEnd); } catch {}
          }
        }
      }
    }
  }

  function setWorkspaceMeta(meta) {
    const prevActive = internal.workspaceMeta.active;
    const prevWritable = internal.workspaceMeta.writable;
    internal.workspaceMeta = {
      active: meta?.active !== undefined ? Boolean(meta.active) : internal.workspaceMeta.active,
      writable: Boolean(meta?.writable),
      hasAgentsFile: Boolean(meta?.hasAgentsFile),
      agentsPath: meta?.agentsPath || null,
      agentsWords: meta?.agentsWords || 0,
      gitBranch: meta?.gitBranch || null,
      gitDirtyCount: Number(meta?.gitDirtyCount) || 0,
      gitAhead: Number(meta?.gitAhead) || 0,
      gitBehind: Number(meta?.gitBehind) || 0,
    };
    renderAgentsButton();
    if (internal.mode === "files") {
      renderFilesBrowserView();
    } else if (
      internal.mode === "scratchpad" &&
      internal.open &&
      (prevActive !== internal.workspaceMeta.active || prevWritable !== internal.workspaceMeta.writable)
    ) {
      render();
    }
  }

  function resetSession() {
    internal.openRequestSeq += 1;
    internal.fileGrants.clear();
    if (internal.pendingResolver) {
      const prev = internal.pendingResolver;
      internal.pendingResolver = null;
      prev.resolve("decline");
    }
    internal.recent.clear();
    internal.activePath = null;
    internal.expandedFolds.clear();
    internal.lastClickedSourceLine = null;
    internal.editorDraft = "";
    internal.editorDirty = false;
    if (internal.mode === "scratchpad") internal.mode = "preview";
    scratchpad.clearTransientState();
    setOpen(false);
  }

  function hasFileGrant(path) {
    return internal.fileGrants.has(path);
  }

  async function openFile(path, { preferredMode = null, focusLine = null } = {}) {
    if (!path) return;
    if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
    internal.editorDirty = false;
    // Never overwrite a file that has an active pending diff approval awaiting the user.
    if (internal.pendingResolver && internal.pendingResolver.path === path) {
      const pendingDoc = internal.recent.get(path);
      if (pendingDoc) {
        internal.openRequestSeq += 1;
        internal.activePath = path;
        internal.mode = preferredMode && preferredMode !== "edit" ? preferredMode : "diff";
        setOpen(true);
        render();
        return;
      }
    }
    const reqSeq = ++internal.openRequestSeq;
    setOpen(true);
    try {
      const resp = await fetch(`/v1/workspace/file?path=${encodeURIComponent(path)}`);
      if (reqSeq !== internal.openRequestSeq) return;
      if (!resp.ok) {
        const err = await resp.json().catch(() => ({}));
        showErrorBody(err?.error?.message || `Could not open ${path}`);
        return;
      }
      const data = await resp.json();
      if (reqSeq !== internal.openRequestSeq) return;
      if (internal.pendingResolver && internal.pendingResolver.path === data.path) return;
      const prev = internal.recent.get(data.path);
      const keepApplied = prev?.status === "applied" && prev.afterContent === data.content;
      const doc = {
        path: data.path,
        isMarkdown: Boolean(data.isMarkdown),
        content: data.content || "",
        beforeContent: keepApplied ? prev.beforeContent : null,
        afterContent: data.content || "",
        outline: data.outline || [],
        locks: data.locks || [],
        history: data.history || [],
        totalLines: data.totalLines || 0,
        wordCount: data.wordCount || 0,
        readingMinutes: data.readingMinutes || 0,
        status: keepApplied ? "applied" : "viewing",
        summary: keepApplied ? prev.summary : "",
        statsLabel: keepApplied ? prev.statsLabel : "",
        added: keepApplied ? prev.added : 0,
        removed: keepApplied ? prev.removed : 0,
        editId: keepApplied ? prev.editId : null,
        planId: null,
        forcePrompt: false,
        touchedLocks: [],
        warningLines: [],
      };
      internal.recent.set(doc.path, doc);
      internal.activePath = doc.path;
      internal.expandedFolds.clear();
      internal.lastClickedSourceLine = null;
      internal.editorDraft = doc.content;
      internal.editorDirty = false;
      internal.editorFocusLine = focusLine;
      if (preferredMode) {
        internal.mode = preferredMode;
      } else if (doc.status === "applied" && doc.beforeContent !== null) {
        internal.mode = "diff";
      } else {
        internal.mode = supportsPreview(doc) ? "preview" : "file";
      }
      render();
    } catch (e) {
      showErrorBody(e?.message || "Failed to load file.");
    }
  }

  function enterEditMode(focusLine = null) {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc || !internal.workspaceMeta.writable || doc.status === "pending") return;
    internal.editorDraft = doc.afterContent ?? doc.content ?? "";
    internal.editorDirty = false;
    internal.editorFocusLine = focusLine;
    internal.mode = "edit";
    render();
  }

  async function saveInlineEdit() {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc) return;
    const textarea = bodyEl?.querySelector("#ws-inline-editor");
    const content = textarea ? textarea.value : internal.editorDraft;
    const saveBtn = bodyEl?.querySelector("#ws-editor-save");
    if (saveBtn) {
      saveBtn.disabled = true;
      saveBtn.textContent = "Saving...";
    }
    try {
      const resp = await fetch("/v1/workspace/save", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ path: doc.path, content }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        const errEl = bodyEl?.querySelector("#ws-editor-status");
        if (errEl) errEl.textContent = data?.error?.message || "Could not save file.";
        if (saveBtn) {
          saveBtn.disabled = false;
          saveBtn.textContent = "Save";
        }
        return;
      }
      doc.content = data.content || "";
      doc.afterContent = data.content || "";
      doc.beforeContent = null;
      doc.outline = data.outline || [];
      doc.locks = data.locks || [];
      doc.history = data.history || doc.history || [];
      doc.totalLines = data.totalLines || 0;
      doc.wordCount = data.wordCount || 0;
      doc.readingMinutes = data.readingMinutes || 0;
      doc.status = "viewing";
      doc.added = 0;
      doc.removed = 0;
      internal.editorDraft = doc.content;
      internal.editorDirty = false;
      internal.mode = supportsPreview(doc) ? "preview" : "file";
      render();
      if (onFilesChanged) onFilesChanged();
    } catch (e) {
      const errEl = bodyEl?.querySelector("#ws-editor-status");
      if (errEl) errEl.textContent = e?.message || "Save failed.";
      if (saveBtn) {
        saveBtn.disabled = false;
        saveBtn.textContent = "Save";
      }
    }
  }

  async function createAgentsFromTemplate(template) {
    try {
      const resp = await fetch("/v1/workspace/agents/init", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ template }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        if (resp.status === 409) {
          await openFile("AGENTS.md", { preferredMode: "edit" });
          return;
        }
        showErrorBody(data?.error?.message || "Could not create AGENTS.md.");
        return;
      }
      const doc = {
        path: data.path || "AGENTS.md",
        isMarkdown: true,
        content: data.content || "",
        beforeContent: null,
        afterContent: data.content || "",
        outline: data.outline || [],
        locks: data.locks || [],
        history: data.history || [],
        totalLines: data.totalLines || 0,
        wordCount: data.wordCount || 0,
        readingMinutes: data.readingMinutes || 0,
        status: "viewing",
        summary: "",
        statsLabel: "",
        added: 0,
        removed: 0,
        editId: null,
        planId: null,
        forcePrompt: false,
        touchedLocks: [],
        warningLines: [],
      };
      internal.recent.set(doc.path, doc);
      internal.activePath = doc.path;
      internal.editorDraft = doc.content;
      internal.editorDirty = false;
      internal.editorFocusLine = 1;
      internal.mode = "edit";
      internal.workspaceMeta.hasAgentsFile = true;
      internal.workspaceMeta.agentsPath = doc.path;
      internal.workspaceMeta.agentsWords = doc.wordCount;
      render();
      if (onFilesChanged) onFilesChanged();
    } catch (e) {
      showErrorBody(e?.message || "Could not create AGENTS.md.");
    }
  }

  function openAgentsAction() {
    setOpen(true);
    if (internal.workspaceMeta.hasAgentsFile) {
      openFile(internal.workspaceMeta.agentsPath || "AGENTS.md");
    } else {
      internal.mode = "agents-setup";
      render();
    }
  }

  /**
   * Opens a staged edit/write plan in the split pane and returns a Promise resolving to:
   * "apply" | "allow-file" | "decline"
   */
  function reviewPlan(plan, signal) {
    internal.openRequestSeq += 1;
    const prev = internal.recent.get(plan.path);
    const doc = {
      path: plan.path,
      isMarkdown: Boolean(plan.isMarkdown),
      content: plan.afterContent || "",
      beforeContent: plan.beforeContent || "",
      afterContent: plan.afterContent || "",
      outline: plan.outline || [],
      locks: plan.locks || prev?.locks || [],
      history: prev?.history || [],
      totalLines: plan.totalLines || 0,
      wordCount: plan.wordCount || 0,
      readingMinutes: plan.readingMinutes || 0,
      status: "pending",
      kind: plan.kind || "edit",
      summary: plan.summary || `Edit ${plan.path}`,
      statsLabel: plan.statsLabel || "",
      added: plan.added || 0,
      removed: plan.removed || 0,
      planId: plan.planId,
      editId: null,
      matchedBy: plan.matchedBy || null,
      forcePrompt: Boolean(plan.forcePrompt),
      touchedLocks: plan.touchedLocks || [],
      warningLines: plan.warningLines || [],
    };
    internal.recent.set(doc.path, doc);
    internal.activePath = doc.path;
    internal.expandedFolds.clear();
    internal.showDiffHighlights = true;
    internal.mode = "diff";
    setOpen(true);
    render();
    scrollToFirstChange();

    return new Promise((resolve) => {
      if (signal?.aborted) {
        resolve("decline");
        return;
      }
      const onAbort = () => {
        if (internal.pendingResolver?.planId === plan.planId) {
          internal.pendingResolver = null;
          markDocStatus(plan.path, "declined");
          resolve("decline");
        }
      };
      signal?.addEventListener("abort", onAbort, { once: true });
      internal.pendingResolver = {
        planId: plan.planId,
        path: plan.path,
        resolve: (decision) => {
          signal?.removeEventListener("abort", onAbort);
          resolve(decision);
        },
      };
    });
  }

  function showAppliedPlan(plan, appliedResp) {
    const prev = internal.recent.get(appliedResp.path || plan.path);
    const content = appliedResp.content ?? plan.afterContent ?? "";
    const doc = {
      path: appliedResp.path || plan.path,
      isMarkdown: Boolean(plan.isMarkdown),
      content,
      beforeContent: plan.beforeContent || "",
      afterContent: content,
      outline: appliedResp.outline || plan.outline || [],
      locks: appliedResp.locks || prev?.locks || [],
      history: appliedResp.history || prev?.history || [],
      totalLines: splitLines(content).length,
      wordCount: appliedResp.wordCount ?? plan.wordCount ?? 0,
      readingMinutes: appliedResp.readingMinutes ?? plan.readingMinutes ?? 0,
      status: "applied",
      kind: plan.kind || "edit",
      summary: appliedResp.summary || plan.summary,
      statsLabel: plan.statsLabel || "",
      added: plan.added || 0,
      removed: plan.removed || 0,
      planId: null,
      editId: appliedResp.editId || null,
      forcePrompt: false,
      touchedLocks: [],
      warningLines: [],
    };
    internal.recent.set(doc.path, doc);
    internal.activePath = doc.path;
    internal.expandedFolds.clear();
    setOpen(true);
    render();
    scrollToFirstChange();
    if (onFilesChanged) onFilesChanged();
  }

  function markDocStatus(path, status) {
    const doc = internal.recent.get(path);
    if (!doc) return;
    doc.status = status;
    doc.planId = null;
    doc.forcePrompt = false;
    doc.touchedLocks = [];
    doc.warningLines = [];
    if (status === "declined") {
      doc.afterContent = doc.beforeContent;
      doc.content = doc.beforeContent;
    }
    render();
  }

  function focusPath(path, preferredMode = null) {
    const existing = internal.recent.get(path);
    if (existing) {
      internal.activePath = path;
      if (preferredMode) internal.mode = preferredMode;
      setOpen(true);
      render();
      scrollToFirstChange();
    } else {
      openFile(path, { preferredMode });
    }
  }

  function showErrorBody(message) {
    if (!bodyEl) return;
    bodyEl.innerHTML = `<div class="ws-pane-empty">${escapeHTML(message)}</div>`;
  }

  async function toggleLockRange(path, startLine, endLine, label = null) {
    const doc = internal.recent.get(path);
    if (!doc) return;
    const existing = findOverlappingLock(doc.locks, startLine, endLine);
    try {
      if (existing) {
        if (existing.source === "inline") return;
        const resp = await fetch("/v1/workspace/unlock", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ path, id: existing.id }),
        });
        if (resp.ok) {
          const data = await resp.json();
          doc.locks = data.locks || [];
          render();
          if (onFilesChanged) onFilesChanged();
        }
      } else {
        const resp = await fetch("/v1/workspace/locks", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ path, startLine, endLine, label }),
        });
        if (resp.ok) {
          const data = await resp.json();
          doc.locks = data.locks || [];
          render();
          if (onFilesChanged) onFilesChanged();
        }
      }
    } catch {
      // Locks remain authoritative on server.
    }
  }

  async function restoreSnapshot(editId, state = "before") {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc || doc.status === "pending" || internal.pendingResolver?.path === doc.path) return;
    try {
      const resp = await fetch("/v1/workspace/restore", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ editId, state }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        showErrorBody(data?.error?.message || "Could not restore snapshot.");
        return;
      }
      doc.status = "reverted";
      doc.summary = `Restored ${doc.path}`;
      doc.statsLabel = "Previous copy backed up automatically";
      doc.editId = data.safetyRecordId || null;
      doc.content = data.content || "";
      doc.afterContent = data.content || "";
      doc.beforeContent = null;
      doc.outline = data.outline || [];
      doc.locks = data.locks || doc.locks || [];
      doc.history = data.history || doc.history || [];
      doc.totalLines = splitLines(doc.content).length;
      doc.wordCount = data.wordCount || 0;
      doc.readingMinutes = data.readingMinutes || 0;
      doc.added = 0;
      doc.removed = 0;
      internal.mode = supportsPreview(doc) ? "preview" : "file";
      render();
      if (onFilesChanged) onFilesChanged();
    } catch (e) {
      showErrorBody(e?.message || "Restore failed.");
    }
  }

  function renderAgentsButton() {
    if (!agentsBtn) return;
    const { hasAgentsFile, writable, agentsWords } = internal.workspaceMeta;
    if (internal.mode !== "files" || (!hasAgentsFile && !writable)) {
      agentsBtn.hidden = true;
      return;
    }
    agentsBtn.hidden = false;
    agentsBtn.classList.toggle("is-active", hasAgentsFile);
    if (hasAgentsFile) {
      agentsBtn.innerHTML = `<span class="ws-agents-dot"></span><span>AGENTS.md</span>`;
      agentsBtn.title = `Workspace instructions active (${agentsWords} words) · click to view or edit`;
    } else {
      agentsBtn.innerHTML = `${AGENTS_ADD_ICON}<span>AGENTS.md</span>`;
      agentsBtn.title = "Add workspace instructions (voice, style rules, and editing preferences)";
    }
  }

  const filePicker = createFilePicker({
    pickerEl: filePickerEl,
    triggerEl: filePickerBtn,
    iconEl: filePickerIconEl,
    labelEl: filePickerLabelEl,
    popoverEl: filePopoverEl,
    searchEl: filePopoverSearchEl,
    searchIconEl: filePopoverSearchIconEl,
    countEl: filePopoverCountEl,
    changedBtnEl: filePopoverChangedBtn,
    listEl: filePopoverListEl,
    getFiles: () => internal.files,
    getActivePath: () => internal.activePath,
    getRecentPaths: () => [...internal.recent.keys()].reverse(),
    onSelect: (path) => openFile(path),
    icons: { CHECK_ICON },
  });

  const outlinePopovers = bindOutlinePopovers({
    paneEl,
    onJump: (line) => jumpToLine(line),
  });

  function renderFileSelector() {
    filePicker.sync();
  }

  function renderTabs() {
    if (!tabsEl) return;
    // The header file picker already switches files cleanly; only surface tabs when
    // multiple pending approvals are queued at once so nothing gets missed.
    const pendingEntries = [...internal.recent.values()].filter((d) => d.status === "pending");
    if (pendingEntries.length <= 1) {
      tabsEl.hidden = true;
      return;
    }
    tabsEl.hidden = false;
    tabsEl.innerHTML = pendingEntries.map((doc) => {
      const active = doc.path === internal.activePath && internal.mode !== "agents-setup" ? " is-active" : "";
      const name = doc.path.split("/").pop() || doc.path;
      const badge = doc.status === "pending"
        ? `<span class="ws-tab-dot is-pending" title="Pending approval"></span>`
        : "";
      const lockBadge = (doc.locks?.length || 0) > 0
        ? `<span class="ws-tab-lock" title="${doc.locks.length} locked">${LOCK_ICON_CLOSED}</span>`
        : "";
      return (
        `<button class="ws-pane-tab${active}" type="button" data-ws-tab="${escapeHTML(doc.path)}" title="${escapeHTML(doc.path)}">` +
          badge +
          `<span>${escapeHTML(name)}</span>` +
          lockBadge +
        `</button>`
      );
    }).join("");
  }

  function renderModes(doc) {
    if (!modesEl) return;
    if (internal.mode === "agents-setup" || internal.mode === "files" || !doc) {
      modesEl.innerHTML = "";
      return;
    }
    const hasDiff = (doc.status === "pending" || doc.status === "applied") && doc.beforeContent !== null;
    const modes = [];
    if (hasDiff) modes.push({ id: "diff", label: "Diff" });
    if (supportsPreview(doc)) modes.push({ id: "preview", label: "Preview" });
    modes.push({ id: "file", label: supportsPreview(doc) ? "Source" : "File" });
    if (internal.workspaceMeta.writable && doc.status !== "pending") {
      modes.push({ id: "edit", label: internal.editorDirty ? "Edit *" : "Edit" });
    }
    const histCount = doc.history?.length || 0;
    modes.push({
      id: "history",
      label: "History",
      count: histCount,
      title: histCount > 0 ? `History (${histCount} saved snapshots)` : "History",
    });

    if (!modes.some((m) => m.id === internal.mode)) {
      internal.mode = modes[0]?.id || "file";
    }

    modesEl.innerHTML = modes.map((m) => {
      const countBadge = m.count > 0 ? `<span class="ws-mode-count">${m.count}</span>` : "";
      const titleAttr = m.title ? ` title="${escapeHTML(m.title)}"` : "";
      const active = m.id === internal.mode;
      return (
        `<button class="ws-mode-btn" type="button" role="tab" data-ws-mode="${m.id}" aria-pressed="${active}" aria-selected="${active}"${titleAttr}>` +
          `<span>${m.label}</span>` +
          countBadge +
        `</button>`
      );
    }).join("");
  }

  function syncSubbarVisibility() {
    if (!subbarEl) return;
    const showOutline = outlineWrapEl ? !outlineWrapEl.hidden : false;
    const showHunk = hunkNavEl ? !hunkNavEl.hidden : false;
    subbarEl.hidden = !(showOutline || showHunk);
  }

  function renderOutline(doc) {
    if (!outlineWrapEl) return;
    const items = doc?.outline || [];
    // Preview mode embeds the compact Sections picker inside the document bar to avoid extra chrome rows.
    const hideInSubbar = !items.length
      || internal.mode === "preview"
      || internal.mode === "history"
      || internal.mode === "edit"
      || internal.mode === "agents-setup"
      || internal.mode === "files";
    if (hideInSubbar) {
      outlineWrapEl.hidden = true;
      outlineWrapEl.innerHTML = "";
      syncSubbarVisibility();
      return;
    }
    outlineWrapEl.hidden = false;
    outlineWrapEl.innerHTML = buildOutlinePopoverHTML(items, {
      icons: { OUTLINE_ICON, CHEVRON_DOWN_ICON },
    });
    syncSubbarVisibility();
  }

  function renderBanner(doc) {
    if (!bannerEl) return;
    if (!doc || internal.mode === "agents-setup" || internal.mode === "files" || (doc.status !== "pending" && doc.status !== "applied" && doc.status !== "reverted")) {
      bannerEl.hidden = true;
      return;
    }
    bannerEl.hidden = false;
    bannerEl.classList.remove("is-pending", "is-applied", "is-reverted", "is-locked-warning");
    if (doc.status === "pending") {
      bannerEl.classList.add("is-pending");
      if (dismissBannerBtn) dismissBannerBtn.hidden = true;
      if (doc.forcePrompt && doc.touchedLocks?.length) {
        bannerEl.classList.add("is-locked-warning");
        const firstLock = doc.touchedLocks[0];
        const range = firstLock.startLine === firstLock.endLine
          ? `line ${firstLock.startLine}`
          : `lines ${firstLock.startLine}-${firstLock.endLine}`;
        bannerTitleEl.textContent = `Locked lines affected (${range})`;
        bannerSubEl.textContent = doc.warningLines?.[0] || "This edit changes text you locked. Confirm to override, or keep locked.";
        approveOnceBtn.hidden = false;
        approveOnceBtn.innerHTML = `${LOCK_ICON_OPEN}<span>Override lock and apply</span>`;
        approveFileBtn.hidden = true;
        declineBtn.hidden = false;
        declineBtn.innerHTML = `${LOCK_ICON_CLOSED}<span>Keep locked</span>`;
        undoBtn.hidden = true;
      } else if (doc.forcePrompt) {
        bannerEl.classList.add("is-locked-warning");
        bannerTitleEl.textContent = `Protected file: ${doc.path}`;
        bannerSubEl.textContent = doc.warningLines?.[0] || "This file is on your protected warn list. Confirm to apply once, or decline.";
        approveOnceBtn.hidden = false;
        approveOnceBtn.innerHTML = `${CHECK_ICON}<span>Apply once</span>`;
        approveFileBtn.hidden = true;
        declineBtn.hidden = false;
        declineBtn.innerHTML = `<span>Decline</span>`;
        undoBtn.hidden = true;
      } else {
        bannerTitleEl.textContent = doc.summary || `Edit ${doc.path}`;
        bannerSubEl.textContent = doc.matchedBy === "trimmed"
          ? "Whitespace-normalized match · auto-backup saved"
          : "Auto-backup saved before writing";
        approveOnceBtn.hidden = false;
        approveOnceBtn.innerHTML = `${CHECK_ICON}<span>Apply</span>`;
        approveFileBtn.hidden = false;
        approveFileBtn.innerHTML = `<span>Allow ${escapeHTML(doc.path.split("/").pop())}</span>`;
        declineBtn.hidden = false;
        declineBtn.innerHTML = `<span>Decline</span>`;
        undoBtn.hidden = true;
      }
    } else if (doc.status === "applied") {
      bannerEl.classList.add("is-applied");
      bannerTitleEl.textContent = `Applied · ${doc.path}`;
      bannerSubEl.textContent = `${doc.statsLabel || "Saved"} · backup stored in History`;
      approveOnceBtn.hidden = true;
      approveFileBtn.hidden = true;
      declineBtn.hidden = true;
      undoBtn.hidden = !doc.editId;
      if (dismissBannerBtn) dismissBannerBtn.hidden = false;
    } else if (doc.status === "reverted") {
      bannerEl.classList.add("is-reverted");
      bannerTitleEl.textContent = doc.summary || `Restored · ${doc.path}`;
      bannerSubEl.textContent = doc.statsLabel || "Previous file contents restored";
      approveOnceBtn.hidden = true;
      approveFileBtn.hidden = true;
      declineBtn.hidden = true;
      undoBtn.hidden = true;
      if (dismissBannerBtn) dismissBannerBtn.hidden = false;
    }
  }

  function renderDiffView(doc) {
    const ops = computeFullLineOps(doc.beforeContent || "", doc.afterContent || "");
    const changedIdxs = [];
    for (let i = 0; i < ops.length; i++) {
      if (ops[i].type !== "equal") changedIdxs.push(i);
    }

    if (!changedIdxs.length) {
      if (hunkNavEl) hunkNavEl.hidden = true;
      syncSubbarVisibility();
      bodyEl.innerHTML = `<div class="ws-pane-empty">No line differences.</div>`;
      return;
    }

    const ctx = 3;
    const hunks = [];
    for (const idx of changedIdxs) {
      const lo = Math.max(0, idx - ctx);
      const hi = Math.min(ops.length - 1, idx + ctx);
      if (hunks.length && lo <= hunks[hunks.length - 1][1] + 1) {
        hunks[hunks.length - 1][1] = Math.max(hunks[hunks.length - 1][1], hi);
      } else {
        hunks.push([lo, hi]);
      }
    }

    internal.hunkIndices = hunks.map((_, i) => i);
    if (internal.activeHunk >= hunks.length) internal.activeHunk = 0;
    if (hunkNavEl) {
      hunkNavEl.hidden = hunks.length <= 1;
      if (hunkLabelEl) hunkLabelEl.textContent = `Change ${internal.activeHunk + 1} / ${hunks.length}`;
    }
    syncSubbarVisibility();

    const rows = [];
    let cursor = 0;
    for (let h = 0; h < hunks.length; h++) {
      const [lo, hi] = hunks[h];
      if (lo > cursor) {
        const foldKey = `${cursor}:${lo}`;
        if (internal.expandedFolds.has(foldKey)) {
          appendOpsRows(rows, ops, cursor, lo - 1, null, doc.locks);
        } else {
          const hiddenCount = lo - cursor;
          rows.push(
            `<button class="ws-diff-fold" type="button" data-ws-fold="${foldKey}">` +
              `⋯ Show ${hiddenCount} unchanged ${hiddenCount === 1 ? "line" : "lines"}` +
            `</button>`
          );
        }
      }
      appendOpsRows(rows, ops, lo, hi, h, doc.locks);
      cursor = hi + 1;
    }
    if (cursor < ops.length) {
      const foldKey = `${cursor}:${ops.length}`;
      if (internal.expandedFolds.has(foldKey)) {
        appendOpsRows(rows, ops, cursor, ops.length - 1, null, doc.locks);
      } else {
        const hiddenCount = ops.length - cursor;
        rows.push(
          `<button class="ws-diff-fold" type="button" data-ws-fold="${foldKey}">` +
            `⋯ Show ${hiddenCount} unchanged ${hiddenCount === 1 ? "line" : "lines"}` +
          `</button>`
        );
      }
    }

    bodyEl.innerHTML = `<div class="ws-diff-table" role="region" aria-label="Unified diff">${rows.join("")}</div>`;
  }

  function appendOpsRows(rows, ops, from, to, hunkIndex, locks) {
    let i = from;
    let markedHunk = false;
    while (i <= to) {
      const op = ops[i];
      if (op.type === "remove") {
        let rEnd = i;
        while (rEnd + 1 <= to && ops[rEnd + 1].type === "remove") rEnd++;
        let aStart = rEnd + 1;
        let aEnd = aStart - 1;
        while (aEnd + 1 <= to && ops[aEnd + 1].type === "add") aEnd++;

        const rCount = rEnd - i + 1;
        const aCount = aEnd - aStart + 1;
        const pairCount = Math.min(rCount, aCount);
        const delHTMLs = [];
        const addHTMLs = [];
        for (let k = 0; k < pairCount; k++) {
          const pair = highlightIntralinePair(ops[i + k].text, ops[aStart + k].text);
          delHTMLs.push(pair.oldHTML);
          addHTMLs.push(pair.newHTML);
        }
        for (let k = 0; k < rCount; k++) {
          const cur = ops[i + k];
          const hunkAttr = !markedHunk && hunkIndex !== null ? ` data-ws-hunk="${hunkIndex}"` : "";
          if (hunkAttr) markedHunk = true;
          const locked = Boolean(cur.oldLine && findOverlappingLock(locks, cur.oldLine, cur.oldLine));
          const html = k < pairCount ? delHTMLs[k] : escapeHTML(cur.text);
          rows.push(diffRowHTML("del", cur.oldLine, "", "-", html, hunkAttr, locked));
        }
        for (let k = 0; k < aCount; k++) {
          const cur = ops[aStart + k];
          const hunkAttr = !markedHunk && hunkIndex !== null ? ` data-ws-hunk="${hunkIndex}"` : "";
          if (hunkAttr) markedHunk = true;
          const html = k < pairCount ? addHTMLs[k] : escapeHTML(cur.text);
          rows.push(diffRowHTML("add", "", cur.newLine, "+", html, hunkAttr, false));
        }
        i = aCount > 0 ? aEnd + 1 : rEnd + 1;
        continue;
      }

      if (op.type === "add") {
        const hunkAttr = !markedHunk && hunkIndex !== null ? ` data-ws-hunk="${hunkIndex}"` : "";
        if (hunkAttr) markedHunk = true;
        rows.push(diffRowHTML("add", "", op.newLine, "+", escapeHTML(op.text), hunkAttr, false));
      } else {
        const locked = Boolean(op.oldLine && findOverlappingLock(locks, op.oldLine, op.oldLine));
        rows.push(diffRowHTML("ctx", op.oldLine, op.newLine, " ", escapeHTML(op.text), "", locked));
      }
      i++;
    }
  }

  function diffRowHTML(kind, oldNum, newNum, sign, contentHTML, extraAttr, isLocked) {
    const lineAttr = newNum ? ` data-ws-line="${newNum}"` : (oldNum ? ` data-ws-line="${oldNum}"` : "");
    const lockCls = isLocked ? " is-locked-line" : "";
    return (
      `<div class="ws-diff-row is-${kind}${lockCls}"${extraAttr}${lineAttr}>` +
        `<span class="ws-diff-ln">${oldNum}</span>` +
        `<span class="ws-diff-ln">${newNum}</span>` +
        `<span class="ws-diff-sign">${sign}</span>` +
        `<span class="ws-diff-code">${contentHTML || " "}</span>` +
      `</div>`
    );
  }

  function renderFileView(doc) {
    if (hunkNavEl) hunkNavEl.hidden = true;
    const lines = splitLines(doc.afterContent ?? doc.content ?? "");
    const hasChanges = doc.beforeContent !== null && doc.beforeContent !== doc.afterContent;
    const changedSet = new Set();
    if (hasChanges && internal.showDiffHighlights) {
      const ops = computeFullLineOps(doc.beforeContent, doc.afterContent);
      for (const op of ops) {
        if (op.type === "add" && op.newLine) changedSet.add(op.newLine);
      }
    }
    const toggleBtn = hasChanges
      ? `<button class="ws-doc-action" type="button" data-ws-toggle-highlights>${internal.showDiffHighlights ? `${EYE_OFF_ICON}<span>Hide changes</span>` : `${EYE_ICON}<span>Show changes</span>`}</button>`
      : "";
    const lockHint = doc.status === "pending"
      ? (toggleBtn ? `<div class="ws-lock-tip ws-lock-tip--row"><span>Pending review</span>${toggleBtn}</div>` : "")
      : `<div class="ws-lock-tip ws-lock-tip--row"><span>Click a line number to lock it, or Shift-click a second line to lock a range.</span>${toggleBtn}</div>`;

    let firstChangedMarked = false;
    const html = lines.map((line, idx) => {
      const num = idx + 1;
      const isChanged = changedSet.has(num);
      const lockObj = findOverlappingLock(doc.locks, num, num);
      const cls = [
        "ws-code-row",
        isChanged ? "is-changed" : "",
        lockObj ? "is-locked-line" : "",
      ].filter(Boolean).join(" ");
      const firstAttr = isChanged && !firstChangedMarked ? ` data-ws-first-change="true"` : "";
      if (firstAttr) firstChangedMarked = true;
      const title = lockObj
        ? `Locked (${lockObj.startLine === lockObj.endLine ? `L${lockObj.startLine}` : `L${lockObj.startLine}-L${lockObj.endLine}`}). Click to unlock.`
        : "Click to lock line (Shift-click to lock a range)";
      return (
        `<div class="${cls}" data-ws-line="${num}"${firstAttr}>` +
          `<button class="ws-file-ln" type="button" data-ws-lock-line="${num}" title="${escapeHTML(title)}">` +
            (lockObj ? `<span class="ws-ln-lock">${LOCK_ICON_CLOSED}</span>` : "") +
            `<span>${num}</span>` +
          `</button>` +
          `<span class="ws-file-code">${escapeHTML(line) || " "}</span>` +
        `</div>`
      );
    }).join("");
    bodyEl.innerHTML = lockHint + `<div class="ws-file-view">${html || `<div class="ws-pane-empty">(empty file)</div>`}</div>`;
  }

  function renderMarkdownPreview(doc) {
    if (hunkNavEl) hunkNavEl.hidden = true;
    syncSubbarVisibility();
    const afterText = doc.afterContent ?? doc.content ?? "";
    const parsedFM = parseFrontMatter(afterText);
    const { blocks, refLinks } = segmentMarkdownBlocks(parsedFM.bodyText, parsedFM.bodyStartLine);

    const hasDiff = doc.beforeContent !== null && doc.beforeContent !== afterText;
    const beforeSet = new Set();
    if (hasDiff && internal.showDiffHighlights && doc.beforeContent) {
      const beforeFM = parseFrontMatter(doc.beforeContent);
      for (const b of segmentMarkdownBlocks(beforeFM.bodyText, beforeFM.bodyStartLine).blocks) {
        beforeSet.add(b.raw.trim());
      }
    }
    const showChanged = hasDiff && internal.showDiffHighlights;
    const canEdit = internal.workspaceMeta.writable && doc.status !== "pending";
    const isAgents = isAgentsFilename(doc.path);

    const metaParts = [];
    if (doc.wordCount > 0) metaParts.push(`${doc.wordCount.toLocaleString()} words`);
    if (doc.readingMinutes > 0) metaParts.push(`${doc.readingMinutes} min read`);
    const lockCount = doc.locks?.length || 0;
    if (lockCount > 0) metaParts.push(`${lockCount} locked`);

    const outlineItems = doc.outline || [];
    const inlineOutlineHTML = outlineItems.length
      ? `<div class="ws-outline-wrap is-inline">` +
          buildOutlinePopoverHTML(outlineItems, { icons: { OUTLINE_ICON, CHEVRON_DOWN_ICON } }) +
        `</div>`
      : "";

    const docHeaderHTML =
      `<div class="ws-doc-header">` +
        `<div class="ws-doc-header-left">` +
          inlineOutlineHTML +
          `<div class="ws-doc-meta">${escapeHTML(metaParts.join(" · ") || `${doc.totalLines} lines`)}</div>` +
        `</div>` +
        `<div class="ws-doc-header-actions">` +
          (hasDiff
            ? `<button class="ws-doc-action" type="button" data-ws-toggle-highlights title="Toggle change highlights in preview">${internal.showDiffHighlights ? `${EYE_OFF_ICON}<span>Hide changes</span>` : `${EYE_ICON}<span>Show changes</span>`}</button>`
            : "") +
          `<button class="ws-doc-action" type="button" data-ws-export-html title="Export standalone offline HTML report"><span>Export HTML</span></button>` +
          `<button class="ws-doc-action" type="button" data-ws-copy-doc title="Copy Markdown">${COPY_ICON}<span>Copy</span></button>` +
        `</div>` +
      `</div>`;

    const agentsNoticeHTML = isAgents
      ? `<div class="ws-agents-active-banner">` +
          `<span class="ws-agents-dot"></span>` +
          `<span>Loaded automatically into every chat turn for this workspace.</span>` +
        `</div>`
      : "";

    const frontMatterHTML = parsedFM.properties.length
      ? `<dl class="ws-frontmatter">` +
          parsedFM.properties.map((p) => (
            `<div class="ws-fm-row">` +
              `<dt class="ws-fm-key">${escapeHTML(p.key)}</dt>` +
              `<dd class="ws-fm-val">${escapeHTML(p.value)}</dd>` +
            `</div>`
          )).join("") +
        `</dl>`
      : "";

    let firstMarked = false;
    const renderedBlocks = blocks.map((block) => {
      const isChanged = showChanged && !beforeSet.has(block.raw.trim());
      const lockObj = findOverlappingLock(doc.locks, block.startLine, block.endLine);
      const isInlineLock = lockObj?.source === "inline";
      const cls = [
        "ws-md-block",
        `is-${block.kind}`,
        isChanged ? "ws-md-changed" : "",
        lockObj ? "is-locked" : "",
      ].filter(Boolean).join(" ");
      const firstAttr = isChanged && !firstMarked ? ` data-ws-first-change="true"` : "";
      if (firstAttr) firstMarked = true;
      const rangeLabel = block.startLine === block.endLine
        ? `L${block.startLine}`
        : `L${block.startLine}-L${block.endLine}`;
      const lockTitle = lockObj
        ? (isInlineLock ? `Inline lock (${rangeLabel})` : `Locked (${rangeLabel}). Click to unlock.`)
        : `Lock this ${block.kind} (${rangeLabel}) so the assistant checks before editing it`;
      const blockHTML = renderMarkdown(block.raw, refLinks);
      return (
        `<div class="${cls}" data-ws-line="${block.startLine}" data-ws-end="${block.endLine}"${firstAttr}>` +
          `<div class="ws-block-rail">` +
            `<button class="ws-block-lock-btn${lockObj ? " is-active" : ""}" type="button" ` +
              `data-ws-block-lock="${block.startLine}:${block.endLine}" ` +
              `title="${escapeHTML(lockTitle)}" aria-label="${escapeHTML(lockTitle)}" aria-pressed="${String(Boolean(lockObj))}" ${isInlineLock ? "disabled" : ""}>` +
              (lockObj ? LOCK_ICON_CLOSED : LOCK_ICON_OPEN) +
            `</button>` +
            (canEdit
              ? `<button class="ws-block-edit-btn" type="button" data-ws-edit-doc="${block.startLine}" title="Edit at line ${block.startLine}" aria-label="Edit at line ${block.startLine}">${EDIT_ICON}</button>`
              : "") +
          `</div>` +
          `<div class="ws-md-block-inner">` +
            blockHTML +
          `</div>` +
          (lockObj ? `<span class="ws-block-lock-tag" aria-hidden="true">${LOCK_ICON_CLOSED} ${rangeLabel}${isInlineLock ? " inline" : ""}</span>` : "") +
        `</div>`
      );
    }).join("");

    const emptyNotice = !blocks.length && !parsedFM.properties.length
      ? `<p class="ws-pane-empty">(empty Markdown file)</p>`
      : "";

    bodyEl.innerHTML =
      `<div class="ws-doc-sheet">` +
        docHeaderHTML +
        agentsNoticeHTML +
        `<article class="ws-md-preview md">${frontMatterHTML}${renderedBlocks}${emptyNotice}</article>` +
      `</div>`;
    hydrateAll(bodyEl);
  }

  function renderHtmlArtifactPreview(doc) {
    if (hunkNavEl) hunkNavEl.hidden = true;
    syncSubbarVisibility();
    const rawHtml = doc.afterContent ?? doc.content ?? "";
    const fileName = String(doc.path || "artifact.html").split("/").pop();
    bodyEl.innerHTML =
      `<div class="ws-html-preview-shell">` +
        `<div class="ws-html-bar">` +
          `<div class="ws-html-bar-left">` +
            `<strong class="ws-html-name">${escapeHTML(fileName)}</strong>` +
            `<span class="ws-html-badge" title="Runs in an isolated null-origin iframe with network blocked">Sandboxed</span>` +
          `</div>` +
          `<div class="ws-html-bar-actions">` +
            `<button class="ws-doc-action" type="button" data-ws-html-reload title="Reload preview"><span>Reload</span></button>` +
            `<button class="ws-doc-action" type="button" data-ws-html-download title="Download standalone HTML"><span>Download</span></button>` +
          `</div>` +
        `</div>` +
        `<iframe class="ws-html-iframe" sandbox="allow-scripts" referrerpolicy="no-referrer" title="${escapeHTML(fileName)}"></iframe>` +
      `</div>`;
    const frame = bodyEl.querySelector(".ws-html-iframe");
    loadCanvasAssets().then(({ bundleJs }) => {
      if (frame && frame.isConnected) {
        frame.srcdoc = buildSandboxedArtifactHtml(rawHtml, bundleJs);
      }
    });
  }

  function renderEditView(doc) {
    if (hunkNavEl) hunkNavEl.hidden = true;
    const isAgents = isAgentsFilename(doc.path);
    const subtitle = isAgents
      ? "Changes take effect on the next chat turn · backup saved on disk"
      : "Cmd+S to save · automatic backup saved in History";
    bodyEl.innerHTML =
      `<div class="ws-editor-shell">` +
        `<div class="ws-editor-bar">` +
          `<div class="ws-editor-info">` +
            `<strong class="ws-editor-path">${escapeHTML(doc.path)}</strong>` +
            `<span class="ws-editor-status" id="ws-editor-status">${escapeHTML(subtitle)}</span>` +
          `</div>` +
          `<div class="ws-editor-actions">` +
            `<button class="app-btn app-btn--outline" type="button" id="ws-editor-cancel">${X_ICON}<span>Cancel</span></button>` +
            `<button class="app-btn ws-btn-apply" type="button" id="ws-editor-save">${CHECK_ICON}<span>Save</span></button>` +
          `</div>` +
        `</div>` +
        `<textarea class="ws-inline-editor" id="ws-inline-editor" spellcheck="${doc.isMarkdown ? "true" : "false"}">${escapeHTML(internal.editorDraft)}</textarea>` +
      `</div>`;

    const textarea = bodyEl.querySelector("#ws-inline-editor");
    const saveBtn = bodyEl.querySelector("#ws-editor-save");
    const cancelBtn = bodyEl.querySelector("#ws-editor-cancel");

    textarea?.addEventListener("input", () => {
      internal.editorDraft = textarea.value;
      if (!internal.editorDirty) {
        internal.editorDirty = true;
        renderModes(doc);
      }
    });
    textarea?.addEventListener("keydown", (e) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "s") {
        e.preventDefault();
        e.stopPropagation();
        saveInlineEdit();
      } else if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
        internal.editorDirty = false;
        internal.mode = supportsPreview(doc) ? "preview" : "file";
        render();
      }
    });
    saveBtn?.addEventListener("click", () => saveInlineEdit());
    cancelBtn?.addEventListener("click", () => {
      if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
      internal.editorDirty = false;
      internal.mode = supportsPreview(doc) ? "preview" : "file";
      render();
    });

    if (textarea) {
      requestAnimationFrame(() => {
        textarea.focus();
        if (internal.editorFocusLine && internal.editorFocusLine > 1) {
          const pos = lineOffsetInText(textarea.value, internal.editorFocusLine);
          textarea.setSelectionRange(pos, pos);
          const ratio = Math.min(1, internal.editorFocusLine / Math.max(1, splitLines(textarea.value).length));
          textarea.scrollTop = Math.max(0, textarea.scrollHeight * ratio - textarea.clientHeight * 0.35);
          internal.editorFocusLine = null;
        }
      });
    }
  }

  function renderFilesBrowserView() {
    renderFilesBrowser({
      bodyEl,
      hunkNavEl,
      internal,
      onAttachFile,
      isFileAttached,
      onFilesChanged,
      openFile,
      icons: { CHECK_ICON, PLUS_ICON },
    });
  }

  function renderAgentsSetupView() {
    if (hunkNavEl) hunkNavEl.hidden = true;
    bodyEl.innerHTML =
      `<div class="ws-agents-setup">` +
        `<div class="ws-agents-setup-head">` +
          `<h2>Add workspace instructions</h2>` +
          `<p>Create an <code>AGENTS.md</code> file at the root of your working folder. Every chat turn reads it automatically so the assistant matches your voice, structure, and rules.</p>` +
        `</div>` +
        `<div class="ws-agents-templates">` +
          `<button class="ws-agents-card" type="button" data-ws-agents-tpl="writing">` +
            `<div class="ws-agents-card-top"><strong>Writing and voice</strong><span class="ws-agents-badge">Recommended</span></div>` +
            `<p>Tone, prose rules, words to avoid, targeted draft editing habits, and locked-line discipline.</p>` +
          `</button>` +
          `<button class="ws-agents-card" type="button" data-ws-agents-tpl="notes">` +
            `<div class="ws-agents-card-top"><strong>Notes and research</strong></div>` +
            `<p>Preserves YAML frontmatter, scannable headings, and clean separation between facts and rough ideas.</p>` +
          `</button>` +
          `<button class="ws-agents-card" type="button" data-ws-agents-tpl="code">` +
            `<div class="ws-agents-card-top"><strong>Code project</strong></div>` +
            `<p>Outline-first navigation, minimal targeted diffs, API stability, and build or test commands.</p>` +
          `</button>` +
        `</div>` +
      `</div>`;
  }

  function renderHistoryView(doc) {
    if (hunkNavEl) hunkNavEl.hidden = true;
    const items = doc.history || [];
    if (!items.length) {
      bodyEl.innerHTML =
        `<div class="ws-history-view">` +
          `<div class="ws-pane-empty">No saved snapshots for this file yet. Every edit automatically saves a backup on disk before writing.</div>` +
        `</div>`;
      return;
    }

    const cards = items.map((snap) => {
      const when = formatRelativeTime(snap.timestampISO || snap.timestamp);
      const stats = [];
      if (snap.addedLines) stats.push(`<span class="ws-stat-add">+${snap.addedLines}</span>`);
      if (snap.removedLines) stats.push(`<span class="ws-stat-del">-${snap.removedLines}</span>`);
      const statsHTML = stats.length ? stats.join(" ") : `<span class="ws-stat-lines">snapshot</span>`;
      const label = snap.toolName === "restore"
        ? "Safety backup before restore"
        : snap.toolName === "manual_edit"
          ? `Direct edit · ${snap.summary}`
          : (snap.summary || snap.toolName);
      return (
        `<div class="ws-history-item">` +
          `<div class="ws-history-meta">` +
            `<div class="ws-history-title">${escapeHTML(label)}</div>` +
            `<div class="ws-history-sub">` +
              `${statsHTML}` +
              (when ? `<span class="ws-history-dot">·</span><span>${escapeHTML(when)}</span>` : "") +
              `<span class="ws-history-dot">·</span>` +
              `<code>${escapeHTML(snap.id)}</code>` +
            `</div>` +
          `</div>` +
          `<div class="ws-history-actions">` +
            (snap.existedBefore
              ? `<button class="app-btn app-btn--outline ws-restore-btn" type="button" data-ws-restore="${escapeHTML(snap.id)}" data-ws-state="before" title="Restore the file to how it looked right before this edit"${doc.status === "pending" ? " disabled" : ""}>Restore before</button>`
              : "") +
            `<button class="app-btn app-btn--outline ws-restore-btn" type="button" data-ws-restore="${escapeHTML(snap.id)}" data-ws-state="after" title="Restore the file to the version saved by this edit"${doc.status === "pending" ? " disabled" : ""}>Restore version</button>` +
          `</div>` +
        `</div>`
      );
    }).join("");

    bodyEl.innerHTML =
      `<div class="ws-history-view">` +
        `<div class="ws-lock-tip">Snapshots persist on disk across sessions. Restoring saves a backup of your current copy first.</div>` +
        `<div class="ws-history-list">${cards}</div>` +
      `</div>`;
  }

  function renderAttachButton() {
    if (!attachFileBtn) return;
    const show = Boolean(
      onAttachFile &&
      internal.activePath &&
      internal.mode !== "files" &&
      internal.mode !== "agents-setup"
    );
    attachFileBtn.hidden = !show;
    if (!show) return;
    const attached = Boolean(isFileAttached && isFileAttached(internal.activePath));
    attachFileBtn.classList.toggle("is-attached", attached);
    attachFileBtn.setAttribute("aria-pressed", String(attached));
    attachFileBtn.innerHTML = attached ? CHECK_ICON : ATTACH_ICON;
    attachFileBtn.title = attached ? "Remove from chat message" : "Attach this file to chat";
  }

  function render() {
    const isScratchpad = internal.mode === "scratchpad";
    if (paneEl) {
      paneEl.classList.toggle("is-scratchpad", isScratchpad);
      paneEl.setAttribute("aria-label", isScratchpad ? "Scratchpad" : "File and diff viewer");
    }
    syncToolbarPressed();

    if (isScratchpad) {
      filePicker.close();
      outlinePopovers.closeAll();
      if (browseFilesBtn) browseFilesBtn.hidden = !internal.workspaceMeta.active;
      if (folderManageBtn) folderManageBtn.hidden = true;
      if (filePickerEl) filePickerEl.hidden = true;
      if (staticTitleEl) {
        staticTitleEl.textContent = "Scratchpad";
        staticTitleEl.hidden = false;
      }
      if (attachFileBtn) attachFileBtn.hidden = true;
      if (protectBtn) protectBtn.hidden = true;
      if (agentsBtn) agentsBtn.hidden = true;
      if (headBarEl) headBarEl.hidden = true;
      if (tabsEl) tabsEl.hidden = true;
      if (bannerEl) bannerEl.hidden = true;
      if (subbarEl) subbarEl.hidden = true;
      if (hunkNavEl) hunkNavEl.hidden = true;
      if (statsEl) statsEl.hidden = true;
      scratchpad.renderInto(bodyEl);
      return;
    }

    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    renderFileSelector();
    renderAttachButton();
    renderProtectButton();
    renderAgentsButton();
    renderTabs();
    renderModes(doc);
    renderOutline(doc);
    renderBanner(doc);

    if (statsEl) {
      if (doc && internal.mode !== "agents-setup" && internal.mode !== "files") {
        const parts = [];
        const hasDiff = doc.added > 0 || doc.removed > 0;
        if (hasDiff) {
          if (doc.added) parts.push(`<span class="ws-stat-add">+${doc.added}</span>`);
          if (doc.removed) parts.push(`<span class="ws-stat-del">-${doc.removed}</span>`);
        } else if (internal.mode !== "preview") {
          if (doc.isMarkdown && doc.wordCount > 0) {
            parts.push(`<span class="ws-stat-lines">${doc.wordCount.toLocaleString()}w · ${doc.readingMinutes}m</span>`);
          } else if (doc.totalLines > 0) {
            parts.push(`<span class="ws-stat-lines">${doc.totalLines} lines</span>`);
          }
          const lockCount = doc.locks?.length || 0;
          if (lockCount > 0) {
            parts.push(`<span class="ws-stat-locks" title="${lockCount} protected range${lockCount === 1 ? "" : "s"}">${LOCK_ICON_CLOSED} ${lockCount}</span>`);
          }
        }
        statsEl.hidden = parts.length === 0;
        statsEl.innerHTML = parts.join(" ");
      } else {
        statsEl.hidden = true;
      }
    }

    if (headBarEl) {
      const hasModes = Boolean(modesEl && modesEl.childElementCount > 0);
      const hasStats = Boolean(statsEl && !statsEl.hidden);
      headBarEl.hidden = !(hasModes || hasStats);
    }

    if (browseFilesBtn) {
      browseFilesBtn.hidden = internal.mode === "files";
    }
    if (folderManageBtn) {
      folderManageBtn.hidden = internal.mode !== "files";
    }
    if (filePickerEl) {
      const showPicker = internal.mode !== "files" && internal.mode !== "agents-setup" && Boolean(doc);
      filePickerEl.hidden = !showPicker;
      if (!showPicker) filePicker.close();
    }
    if (staticTitleEl) {
      staticTitleEl.textContent = "AGENTS.md";
      staticTitleEl.hidden = internal.mode !== "agents-setup";
    }

    if (internal.mode === "files") {
      renderFilesBrowserView();
      return;
    }

    if (internal.mode === "agents-setup") {
      renderAgentsSetupView();
      return;
    }

    if (!doc) {
      if (hunkNavEl) hunkNavEl.hidden = true;
      bodyEl.innerHTML = `<div class="ws-pane-empty">Select a document from your working folder, or ask the assistant to read or edit one.</div>`;
      return;
    }

    if (internal.mode === "edit") {
      renderEditView(doc);
    } else if (internal.mode === "history") {
      renderHistoryView(doc);
    } else if (internal.mode === "diff" && doc.beforeContent !== null) {
      renderDiffView(doc);
    } else if (internal.mode === "preview" && doc.isMarkdown) {
      renderMarkdownPreview(doc);
    } else if (internal.mode === "preview" && isHtmlFilename(doc.path)) {
      renderHtmlArtifactPreview(doc);
    } else {
      renderFileView(doc);
    }
  }

  function scrollToFirstChange() {
    requestAnimationFrame(() => {
      if (!bodyEl) return;
      const target =
        bodyEl.querySelector('[data-ws-hunk="0"]') ||
        bodyEl.querySelector('[data-ws-first-change="true"]');
      if (target) {
        target.scrollIntoView({ behavior: "smooth", block: "center" });
      }
    });
  }

  function jumpToHunk(delta) {
    if (!internal.hunkIndices.length) return;
    internal.activeHunk = (internal.activeHunk + delta + internal.hunkIndices.length) % internal.hunkIndices.length;
    if (hunkLabelEl) {
      hunkLabelEl.textContent = `Change ${internal.activeHunk + 1} / ${internal.hunkIndices.length}`;
    }
    const target = bodyEl?.querySelector(`[data-ws-hunk="${internal.activeHunk}"]`);
    if (target) target.scrollIntoView({ behavior: "smooth", block: "center" });
  }

  function jumpToLine(lineNumber) {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc) return;
    if (internal.mode === "diff" || internal.mode === "history" || internal.mode === "edit") {
      internal.mode = supportsPreview(doc) ? "preview" : "file";
      render();
    }
    requestAnimationFrame(() => {
      if (!bodyEl) return;
      const exact = bodyEl.querySelector(`[data-ws-line="${lineNumber}"]`);
      if (exact) {
        exact.scrollIntoView({ behavior: "smooth", block: "center" });
        exact.classList.add("is-flash");
        setTimeout(() => exact.classList.remove("is-flash"), 900);
      }
    });
  }

  function resolvePending(decision) {
    const pending = internal.pendingResolver;
    if (!pending) return;
    internal.pendingResolver = null;
    if (decision === "allow-file") {
      internal.fileGrants.add(pending.path);
    }
    pending.resolve(decision);
  }

  function resolvePendingPlan(planId, decision) {
    if (!internal.pendingResolver || internal.pendingResolver.planId !== planId) return false;
    resolvePending(decision);
    return true;
  }

  async function handleUndo() {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc || !doc.editId) return;
    undoBtn.disabled = true;
    try {
      const resp = await fetch("/v1/workspace/revert", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ editId: doc.editId }),
      });
      const data = await resp.json();
      if (!resp.ok) {
        bannerSubEl.textContent = data?.error?.message || "Could not undo edit.";
        return;
      }
      doc.status = "reverted";
      doc.summary = `Reverted · ${doc.path}`;
      doc.statsLabel = "Previous file contents restored";
      doc.editId = null;
      doc.content = data.content || "";
      doc.afterContent = data.content || "";
      doc.beforeContent = null;
      doc.outline = data.outline || [];
      doc.locks = data.locks || doc.locks || [];
      doc.history = data.history || doc.history || [];
      doc.totalLines = splitLines(doc.content).length;
      doc.wordCount = data.wordCount || 0;
      doc.readingMinutes = data.readingMinutes || 0;
      doc.added = 0;
      doc.removed = 0;
      internal.mode = supportsPreview(doc) ? "preview" : "file";
      render();
      if (onFilesChanged) onFilesChanged();
    } catch (e) {
      bannerSubEl.textContent = e?.message || "Undo failed.";
    } finally {
      undoBtn.disabled = false;
    }
  }

  // Event wiring
  closeBtn?.addEventListener("click", () => setOpen(false));
  browseFilesBtn?.addEventListener("click", () => {
    filePicker.close();
    outlinePopovers.closeAll();
    if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
    internal.editorDirty = false;
    setOpen(true);
    internal.mode = "files";
    render();
  });
  agentsBtn?.addEventListener("click", () => {
    if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
    internal.editorDirty = false;
    openAgentsAction();
  });
  attachFileBtn?.addEventListener("click", () => {
    if (!internal.activePath || !onAttachFile) return;
    Promise.resolve(onAttachFile(internal.activePath)).then(() => render());
  });
  protectBtn?.addEventListener("click", () => {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc || !internal.canConfigureProtect || !onToggleProtect) return;
    const { exactMatch, globMatch, builtInMatch } = resolveDocProtection(doc.path);
    if (builtInMatch && !globMatch) return;
    onToggleProtect(doc.path, { exactMatch, globMatch, builtInMatch });
  });
  dismissBannerBtn?.addEventListener("click", () => {
    const doc = internal.activePath ? internal.recent.get(internal.activePath) : null;
    if (!doc) return;
    doc.status = "viewing";
    doc.beforeContent = null;
    doc.added = 0;
    doc.removed = 0;
    if (internal.mode === "diff") {
      internal.mode = supportsPreview(doc) ? "preview" : "file";
    }
    render();
  });
  tabsEl?.addEventListener("click", (e) => {
    const btn = e.target.closest("[data-ws-tab]");
    if (!btn) return;
    if (internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
    internal.editorDirty = false;
    internal.openRequestSeq += 1;
    internal.activePath = btn.getAttribute("data-ws-tab");
    internal.expandedFolds.clear();
    internal.lastClickedSourceLine = null;
    if (internal.mode === "agents-setup" || internal.mode === "edit") {
      const doc = internal.recent.get(internal.activePath);
      internal.mode = doc?.isMarkdown ? "preview" : "file";
    }
    render();
  });
  modesEl?.addEventListener("click", (e) => {
    const btn = e.target.closest("[data-ws-mode]");
    if (!btn) return;
    const next = btn.getAttribute("data-ws-mode");
    if (next === "edit") {
      enterEditMode();
    } else {
      if (internal.mode === "edit" && internal.editorDirty && !window.confirm("Discard unsaved edits?")) return;
      internal.editorDirty = false;
      internal.mode = next;
      render();
    }
  });
  hunkPrevBtn?.addEventListener("click", () => jumpToHunk(-1));
  hunkNextBtn?.addEventListener("click", () => jumpToHunk(1));

  bodyEl?.addEventListener("click", (e) => {
    const toggleHighlightsBtn = e.target.closest("[data-ws-toggle-highlights]");
    if (toggleHighlightsBtn) {
      internal.showDiffHighlights = !internal.showDiffHighlights;
      render();
      return;
    }

    const attachBtn = e.target.closest("[data-ws-attach-file]");
    if (attachBtn && onAttachFile) {
      e.stopPropagation();
      const targetPath = attachBtn.getAttribute("data-ws-attach-file");
      if (targetPath) {
        Promise.resolve(onAttachFile(targetPath)).then(() => {
          if (internal.mode === "files") renderFilesBrowserView();
          else render();
        });
      }
      return;
    }

    const openFileBtn = e.target.closest("[data-ws-open-file]");
    if (openFileBtn) {
      const targetPath = openFileBtn.getAttribute("data-ws-open-file");
      if (targetPath) openFile(targetPath);
      return;
    }

    const foldBtn = e.target.closest("[data-ws-fold]");
    if (foldBtn) {
      internal.expandedFolds.add(foldBtn.getAttribute("data-ws-fold"));
      render();
      return;
    }

    const agentsTplBtn = e.target.closest("[data-ws-agents-tpl]");
    if (agentsTplBtn) {
      agentsTplBtn.disabled = true;
      createAgentsFromTemplate(agentsTplBtn.getAttribute("data-ws-agents-tpl"));
      return;
    }

    const copyDocBtn = e.target.closest("[data-ws-copy-doc]");
    if (copyDocBtn && internal.activePath) {
      const doc = internal.recent.get(internal.activePath);
      if (doc) {
        copyPlainText(doc.afterContent ?? doc.content ?? "").then((ok) => {
          if (!ok) return;
          copyDocBtn.innerHTML = `${CHECK_ICON}<span>Copied</span>`;
          setTimeout(() => { copyDocBtn.innerHTML = `${COPY_ICON}<span>Copy</span>`; }, 1400);
        });
      }
      return;
    }

    const copyCodeBtn = e.target.closest("[data-copy-code]");
    if (copyCodeBtn) {
      const code = copyCodeBtn.closest(".md-code")?.querySelector("pre code")?.textContent || "";
      if (code) {
        copyPlainText(code).then((ok) => {
          if (!ok) return;
          const span = copyCodeBtn.querySelector("span");
          if (span) {
            span.textContent = "Copied";
            setTimeout(() => { span.textContent = "Copy"; }, 1400);
          }
        });
      }
      return;
    }

    const exportHtmlBtn = e.target.closest("[data-ws-export-html]");
    if (exportHtmlBtn && internal.activePath) {
      const doc = internal.recent.get(internal.activePath);
      if (doc) {
        const md = doc.afterContent ?? doc.content ?? "";
        const stem = String(doc.path || "report").split("/").pop().replace(/\.[^.]+$/, "") || "report";
        const isDark = document.documentElement.dataset.theme === "dark";
        loadCanvasAssets().then(({ cssText, runtimeJs }) => {
          const html = compileDocument(md, {
            cssText,
            runtimeJs,
            theme: { preset: isDark ? "dark" : "paper" },
          });
          const blob = new Blob([html], { type: "text/html;charset=utf-8" });
          const url = URL.createObjectURL(blob);
          const a = document.createElement("a");
          a.href = url;
          a.download = `${stem}.html`;
          document.body.appendChild(a);
          a.click();
          a.remove();
          setTimeout(() => URL.revokeObjectURL(url), 1000);
        });
      }
      return;
    }

    const reloadHtmlBtn = e.target.closest("[data-ws-html-reload]");
    if (reloadHtmlBtn && internal.activePath) {
      const doc = internal.recent.get(internal.activePath);
      if (doc) renderHtmlArtifactPreview(doc);
      return;
    }

    const dlHtmlBtn = e.target.closest("[data-ws-html-download]");
    if (dlHtmlBtn && internal.activePath) {
      const doc = internal.recent.get(internal.activePath);
      if (doc) {
        const rawHtml = doc.afterContent ?? doc.content ?? "";
        const fileName = String(doc.path || "artifact.html").split("/").pop() || "artifact.html";
        loadCanvasAssets().then(({ bundleJs }) => {
          const standalone = buildSandboxedArtifactHtml(rawHtml, bundleJs);
          const blob = new Blob([standalone], { type: "text/html;charset=utf-8" });
          const url = URL.createObjectURL(blob);
          const a = document.createElement("a");
          a.href = url;
          a.download = fileName;
          document.body.appendChild(a);
          a.click();
          a.remove();
          setTimeout(() => URL.revokeObjectURL(url), 1000);
        });
      }
      return;
    }

    const editDocBtn = e.target.closest("[data-ws-edit-doc]");
    if (editDocBtn) {
      const line = parseInt(editDocBtn.getAttribute("data-ws-edit-doc"), 10) || 1;
      enterEditMode(line);
      return;
    }

    const blockLockBtn = e.target.closest("[data-ws-block-lock]");
    if (blockLockBtn && internal.activePath) {
      const [s, en] = blockLockBtn.getAttribute("data-ws-block-lock").split(":").map((n) => parseInt(n, 10));
      if (s > 0 && en >= s) {
        toggleLockRange(internal.activePath, s, en);
      }
      return;
    }

    const lineLockBtn = e.target.closest("[data-ws-lock-line]");
    if (lineLockBtn && internal.activePath) {
      const lineNum = parseInt(lineLockBtn.getAttribute("data-ws-lock-line"), 10);
      if (lineNum > 0) {
        if (e.shiftKey && internal.lastClickedSourceLine && internal.lastClickedSourceLine !== lineNum) {
          const lo = Math.min(internal.lastClickedSourceLine, lineNum);
          const hi = Math.max(internal.lastClickedSourceLine, lineNum);
          internal.lastClickedSourceLine = null;
          toggleLockRange(internal.activePath, lo, hi);
        } else {
          internal.lastClickedSourceLine = lineNum;
          toggleLockRange(internal.activePath, lineNum, lineNum);
        }
      }
      return;
    }

    const restoreBtn = e.target.closest("[data-ws-restore]");
    if (restoreBtn) {
      const editId = restoreBtn.getAttribute("data-ws-restore");
      const state = restoreBtn.getAttribute("data-ws-state") || "before";
      restoreBtn.disabled = true;
      restoreSnapshot(editId, state);
    }
  });

  // Double-click any paragraph/heading in Markdown Preview to jump into inline Edit at that line.
  bodyEl?.addEventListener("dblclick", (e) => {
    if (internal.mode !== "preview" || !internal.workspaceMeta.writable) return;
    if (e.target.closest("button, a, .md-code")) return;
    const block = e.target.closest(".ws-md-block");
    if (block) {
      const line = parseInt(block.getAttribute("data-ws-line"), 10) || 1;
      enterEditMode(line);
    }
  });

  approveOnceBtn?.addEventListener("click", () => resolvePending("apply"));
  approveFileBtn?.addEventListener("click", () => resolvePending("allow-file"));
  declineBtn?.addEventListener("click", () => resolvePending("decline"));
  undoBtn?.addEventListener("click", handleUndo);

  // Drag-to-resize split pane handle
  if (resizeEl) {
    resizeEl.addEventListener("pointerdown", (e) => {
      e.preventDefault();
      resizeEl.setPointerCapture(e.pointerId);
      document.body.classList.add("is-resizing-ws-pane");
      const onMove = (ev) => {
        const w = Math.max(360, Math.min(window.innerWidth * 0.68, window.innerWidth - ev.clientX - 12));
        internal.widthPx = Math.round(w);
        document.body.style.setProperty("--ws-pane-width", `min(${internal.widthPx}px, 68vw)`);
      };
      const onUp = () => {
        document.body.classList.remove("is-resizing-ws-pane");
        resizeEl.removeEventListener("pointermove", onMove);
        resizeEl.removeEventListener("pointerup", onUp);
        resizeEl.removeEventListener("pointercancel", onUp);
      };
      resizeEl.addEventListener("pointermove", onMove);
      resizeEl.addEventListener("pointerup", onUp);
      resizeEl.addEventListener("pointercancel", onUp);
    });
  }

  function openScratchpad(recordOrId = null, { autoFromTool = false } = {}) {
    if (recordOrId && typeof recordOrId === "object") {
      scratchpad.upsert(recordOrId);
    }
    if (internal.editorDirty && internal.mode === "edit") {
      if (autoFromTool) {
        showToast?.("Sketch ready in Scratchpad (unsaved file edits preserved)");
        return;
      }
      if (!window.confirm("Discard unsaved edits?")) return;
      internal.editorDirty = false;
    }
    if (typeof recordOrId === "string" && recordOrId.trim()) {
      const id = recordOrId.trim();
      if (!scratchpad.hasId(id)) {
        scratchpad.loadRecord(id).then((res) => {
          if (res?.notFound) {
            showToast?.("Sketch was deleted");
            return;
          }
          if (res) {
            scratchpad.setActiveId(id);
            internal.mode = "scratchpad";
            setOpen(true);
            render();
          }
        });
        return;
      }
      if (internal.open && internal.mode === "scratchpad" && scratchpad.getActiveId() === id) {
        return;
      }
      scratchpad.setActiveId(id);
    }
    internal.mode = "scratchpad";
    setOpen(true);
    render();
  }

  function toggleScratchpad() {
    if (internal.open && internal.mode === "scratchpad") {
      setOpen(false);
    } else {
      openScratchpad();
    }
  }

  return {
    isOpen: () => internal.open,
    isScratchpadOpen: () => internal.open && internal.mode === "scratchpad",
    getScratchpadCount: () => scratchpad.count(),
    openScratchpad,
    toggleScratchpad,
    refreshScratchpad: () => scratchpad.refreshList(),
    syncScratchpadTheme: () => scratchpad.syncTheme(),
    closeScratchpadMenus: () => scratchpad.closeMenus({ returnFocus: true }),
    setOpen,
    openBrowser: () => {
      setOpen(true);
      internal.mode = "files";
      render();
    },
    openAgents: () => {
      openAgentsAction();
    },
    close: () => setOpen(false),
    toggle: () => {
      if (internal.open && internal.mode !== "scratchpad") setOpen(false);
      else {
        setOpen(true);
        if (!internal.activePath || internal.mode === "scratchpad") {
          internal.mode = internal.activePath ? (supportsPreview(internal.recent.get(internal.activePath)) ? "preview" : "file") : "files";
        }
        render();
      }
    },
    setWorkspaceFiles,
    setWorkspaceMeta,
    setProtectionState,
    refreshAttachments: () => {
      renderAttachButton();
      if (internal.open && internal.mode === "files") {
        renderFilesBrowserView();
      }
    },
    resetSession,
    hasFileGrant,
    openFile,
    focusPath,
    reviewPlan,
    resolvePendingPlan,
    showAppliedPlan,
    markDocStatus,
  };
}
