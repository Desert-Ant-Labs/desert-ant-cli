/* ============================================================================
 * Custom searchable File Switcher and Sections (Outline) popovers for the
 * Web Chat Files inspector, replacing native OS <select> menus.
 * ============================================================================ */

import { escapeHTML } from "./markdown.js";
import { FILE_ICONS, fileIconMeta, splitFilePath } from "./file-icons.js";

const MAX_RENDERED_FILES = 120;

function scoreFileMatch(filePath, query) {
  if (!query) return 0;
  const full = filePath.toLowerCase();
  const slash = full.lastIndexOf("/");
  const name = slash === -1 ? full : full.slice(slash + 1);

  if (name === query) return 1000;
  if (name.startsWith(query)) return 850 - Math.min(200, name.length);
  const nameIdx = name.indexOf(query);
  if (nameIdx !== -1) return 650 - Math.min(200, nameIdx * 4 + name.length);
  const fullIdx = full.indexOf(query);
  if (fullIdx !== -1) return 450 - Math.min(200, fullIdx * 2 + full.length);

  // Subsequence match on filename first, then full path.
  const subseqScore = (text, base) => {
    let qi = 0;
    let first = -1;
    let last = -1;
    for (let i = 0; i < text.length && qi < query.length; i++) {
      if (text[i] === query[qi]) {
        if (first === -1) first = i;
        last = i;
        qi++;
      }
    }
    if (qi !== query.length) return null;
    const span = last - first + 1;
    return base - Math.min(180, span + first);
  };

  return subseqScore(name, 280) ?? subseqScore(full, 120);
}

export function createFilePicker({
  pickerEl,
  triggerEl,
  iconEl,
  labelEl,
  popoverEl,
  searchEl,
  searchIconEl,
  countEl,
  changedBtnEl,
  listEl,
  getFiles,
  getActivePath,
  getRecentPaths,
  onSelect,
  icons,
}) {
  if (!pickerEl || !triggerEl || !popoverEl || !listEl) {
    return { sync() {}, close() {}, isOpen: () => false };
  }

  const { CHECK_ICON } = icons;
  if (searchIconEl) searchIconEl.innerHTML = FILE_ICONS.search;

  let open = false;
  let query = "";
  let onlyChanged = false;
  let renderedPaths = [];
  let highlightIdx = -1;

  function textFiles() {
    return (getFiles() || []).filter((f) => f.kind === "text" || f.kind === "file");
  }

  function updateTrigger() {
    const activePath = getActivePath();
    if (activePath) {
      const parts = splitFilePath(activePath);
      const icon = fileIconMeta(activePath, "text");
      if (iconEl) {
        iconEl.className = `ws-file-icon ws-file-picker-icon ${icon.cls}`;
        iconEl.innerHTML = icon.svg;
        iconEl.hidden = false;
      }
      if (labelEl) {
        labelEl.textContent = parts.name || activePath;
        labelEl.classList.remove("is-placeholder");
      }
      triggerEl.title = activePath;
    } else {
      if (iconEl) {
        iconEl.innerHTML = "";
        iconEl.hidden = true;
      }
      if (labelEl) {
        labelEl.textContent = "Open file...";
        labelEl.classList.add("is-placeholder");
      }
      triggerEl.title = "Open file in working folder";
    }
  }

  function renderRow(f, idx, activePath) {
    const isActive = f.path === activePath;
    const isHigh = idx === highlightIdx;
    const parts = splitFilePath(f.path);
    const icon = fileIconMeta(f.path, f.kind);
    const gitCls = f.gitStatus === "A" || f.gitStatus === "?"
      ? " is-git-add"
      : (f.gitStatus ? " is-git-mod" : "");
    const gitTag = f.gitStatus
      ? `<span class="ws-git-badge ws-git-badge--${f.gitStatus === "A" ? "add" : (f.gitStatus === "?" ? "untracked" : "mod")}" title="Git status: ${escapeHTML(f.gitStatus)}">${escapeHTML(f.gitStatus)}</span>`
      : "";
    return (
      `<button class="ws-picker-item${isActive ? " is-active" : ""}${isHigh ? " is-highlighted" : ""}" type="button" role="option" aria-selected="${isActive}" data-ws-pick-file="${escapeHTML(f.path)}" data-ws-pick-idx="${idx}" title="${escapeHTML(f.path)}">` +
        `<span class="ws-file-icon ${icon.cls}">${icon.svg}</span>` +
        `<span class="ws-picker-item-copy">` +
          `<span class="ws-picker-item-name${gitCls}">${escapeHTML(parts.name)}</span>` +
          (parts.dir ? `<span class="ws-picker-item-dir">${escapeHTML(parts.dir)}</span>` : "") +
        `</span>` +
        `<span class="ws-picker-item-right">` +
          gitTag +
          (isActive ? `<span class="ws-picker-check" aria-hidden="true">${CHECK_ICON}</span>` : "") +
        `</span>` +
      `</button>`
    );
  }

  function renderList() {
    const all = textFiles();
    const activePath = getActivePath();
    const q = query.trim().toLowerCase();
    const changedCount = all.filter((f) => f.gitStatus).length;

    if (changedBtnEl) {
      if (changedCount > 0) {
        changedBtnEl.hidden = false;
        changedBtnEl.textContent = `Changed (${changedCount})`;
        changedBtnEl.classList.toggle("is-active", onlyChanged);
        changedBtnEl.setAttribute("aria-pressed", String(onlyChanged));
      } else {
        changedBtnEl.hidden = true;
        onlyChanged = false;
      }
    }

    let matched = all.filter((f) => !onlyChanged || Boolean(f.gitStatus));
    if (q) {
      const scored = [];
      for (const f of matched) {
        const s = scoreFileMatch(f.path, q);
        if (s !== null) scored.push({ f, s });
      }
      scored.sort((a, b) => b.s - a.s || a.f.path.localeCompare(b.f.path));
      matched = scored.map((entry) => entry.f);
    }

    const totalMatched = matched.length;
    if (countEl) {
      if (q || onlyChanged) {
        countEl.textContent = `${totalMatched} of ${all.length} ${all.length === 1 ? "file" : "files"}`;
      } else {
        countEl.textContent = `${all.length} ${all.length === 1 ? "file" : "files"}`;
      }
    }

    renderedPaths = [];
    if (!totalMatched) {
      highlightIdx = -1;
      listEl.innerHTML = `<div class="ws-picker-empty">${onlyChanged ? "No uncommitted changes." : (q ? "No matching files." : "No files in this folder yet.")}</div>`;
      return;
    }

    // Group recent files at top when browsing without an active query.
    let recentGroup = [];
    let restGroup = matched;
    if (!q && !onlyChanged && getRecentPaths) {
      const byPath = new Map(matched.map((f) => [f.path, f]));
      const seen = new Set();
      for (const p of getRecentPaths()) {
        if (byPath.has(p) && !seen.has(p)) {
          recentGroup.push(byPath.get(p));
          seen.add(p);
          if (recentGroup.length >= 4) break;
        }
      }
      if (recentGroup.length > 0 && recentGroup.length < matched.length) {
        restGroup = matched.filter((f) => !seen.has(f.path));
      } else {
        recentGroup = [];
      }
    }

    const ordered = [...recentGroup, ...restGroup];
    const capped = ordered.slice(0, MAX_RENDERED_FILES);
    renderedPaths = capped.map((f) => f.path);

    if (highlightIdx < 0 || highlightIdx >= renderedPaths.length) {
      const activeIdx = activePath ? renderedPaths.indexOf(activePath) : -1;
      highlightIdx = activeIdx >= 0 ? activeIdx : 0;
    }

    const parts = [];
    let idx = 0;
    if (recentGroup.length > 0) {
      parts.push(`<div class="ws-picker-section">Recent</div>`);
      for (const f of recentGroup) {
        if (idx >= MAX_RENDERED_FILES) break;
        parts.push(renderRow(f, idx++, activePath));
      }
      if (idx < capped.length) {
        parts.push(`<div class="ws-picker-section">All files</div>`);
      }
    }
    while (idx < capped.length) {
      parts.push(renderRow(capped[idx], idx, activePath));
      idx++;
    }
    if (ordered.length > MAX_RENDERED_FILES) {
      parts.push(`<div class="ws-picker-more">Showing ${MAX_RENDERED_FILES} of ${ordered.length} files · type to search</div>`);
    }
    listEl.innerHTML = parts.join("");
  }

  function updateHighlight(nextIdx) {
    if (!renderedPaths.length) return;
    highlightIdx = (nextIdx + renderedPaths.length) % renderedPaths.length;
    const prev = listEl.querySelector(".ws-picker-item.is-highlighted");
    if (prev) prev.classList.remove("is-highlighted");
    const target = listEl.querySelector(`[data-ws-pick-idx="${highlightIdx}"]`);
    if (target) {
      target.classList.add("is-highlighted");
      target.scrollIntoView({ block: "nearest" });
    }
  }

  function openPopover() {
    if (open) return;
    open = true;
    query = "";
    highlightIdx = -1;
    if (searchEl) searchEl.value = "";
    popoverEl.hidden = false;
    triggerEl.setAttribute("aria-expanded", "true");
    triggerEl.classList.add("is-open");
    renderList();
    requestAnimationFrame(() => {
      searchEl?.focus({ preventScroll: true });
      const activeEl = listEl.querySelector(".ws-picker-item.is-active");
      if (activeEl) activeEl.scrollIntoView({ block: "nearest" });
    });
  }

  function closePopover({ returnFocus = false } = {}) {
    if (!open) return;
    open = false;
    popoverEl.hidden = true;
    triggerEl.setAttribute("aria-expanded", "false");
    triggerEl.classList.remove("is-open");
    if (returnFocus) triggerEl.focus({ preventScroll: true });
  }

  triggerEl.addEventListener("click", (e) => {
    e.stopPropagation();
    if (open) closePopover();
    else openPopover();
  });

  triggerEl.addEventListener("keydown", (e) => {
    if (e.key === "ArrowDown" || e.key === "Enter" || e.key === " ") {
      if (!open) {
        e.preventDefault();
        openPopover();
      }
    }
  });

  searchEl?.addEventListener("input", () => {
    query = searchEl.value;
    highlightIdx = 0;
    renderList();
  });

  popoverEl.addEventListener("keydown", (e) => {
    if (!open) return;
    if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      closePopover({ returnFocus: true });
      return;
    }
    if (e.key === "ArrowDown") {
      e.preventDefault();
      updateHighlight(highlightIdx + 1);
      return;
    }
    if (e.key === "ArrowUp") {
      e.preventDefault();
      updateHighlight(highlightIdx - 1);
      return;
    }
    if (e.key === "Enter") {
      e.preventDefault();
      const targetPath = renderedPaths[highlightIdx] || renderedPaths[0];
      if (targetPath) {
        closePopover();
        onSelect(targetPath);
      }
    }
  });

  changedBtnEl?.addEventListener("click", () => {
    onlyChanged = !onlyChanged;
    highlightIdx = 0;
    renderList();
    searchEl?.focus({ preventScroll: true });
  });

  listEl.addEventListener("click", (e) => {
    const btn = e.target.closest("[data-ws-pick-file]");
    if (!btn) return;
    const path = btn.getAttribute("data-ws-pick-file");
    closePopover();
    if (path) onSelect(path);
  });

  listEl.addEventListener("mousemove", (e) => {
    const btn = e.target.closest("[data-ws-pick-idx]");
    if (!btn) return;
    const idx = parseInt(btn.getAttribute("data-ws-pick-idx"), 10);
    if (!Number.isNaN(idx) && idx !== highlightIdx) {
      const prev = listEl.querySelector(".ws-picker-item.is-highlighted");
      if (prev) prev.classList.remove("is-highlighted");
      highlightIdx = idx;
      btn.classList.add("is-highlighted");
    }
  });

  document.addEventListener("pointerdown", (e) => {
    if (open && !pickerEl.contains(e.target)) {
      closePopover();
    }
  });

  updateTrigger();

  return {
    sync() {
      updateTrigger();
      if (open) renderList();
    },
    close: () => closePopover(),
    isOpen: () => open,
  };
}

export function buildOutlinePopoverHTML(items, { icons }) {
  const { OUTLINE_ICON, CHEVRON_DOWN_ICON } = icons;
  const rows = items.map((item, idx) => {
    const depth = Math.max(0, Math.min(3, (item.level || 1) - 1));
    const wc = item.wordCount ? `${item.wordCount}w` : "";
    return (
      `<button class="ws-outline-item" type="button" role="option" data-ws-outline-line="${item.line}" data-ws-outline-idx="${idx}" style="--outline-depth:${depth}" title="${escapeHTML(item.title)}">` +
        `<span class="ws-outline-item-title">${escapeHTML(item.title)}</span>` +
        `<span class="ws-outline-item-meta">L${item.line}${wc ? ` · ${wc}` : ""}</span>` +
      `</button>`
    );
  }).join("");

  return (
    `<button class="ws-outline-btn" type="button" data-ws-outline-toggle aria-haspopup="listbox" aria-expanded="false">` +
      `<span class="ws-outline-icon" aria-hidden="true">${OUTLINE_ICON}</span>` +
      `<span class="ws-outline-label">Sections (${items.length})</span>` +
      `<span class="ws-outline-chevron" aria-hidden="true">${CHEVRON_DOWN_ICON}</span>` +
    `</button>` +
    `<div class="ws-picker-popover ws-outline-popover" role="listbox" aria-label="Jump to section" hidden>` +
      `<div class="ws-picker-list ws-outline-list">${rows}</div>` +
    `</div>`
  );
}

export function bindOutlinePopovers({ paneEl, onJump }) {
  if (!paneEl) return { closeAll() {} };

  function closeAll({ except = null, returnFocus = false } = {}) {
    for (const pop of paneEl.querySelectorAll(".ws-outline-popover:not([hidden])")) {
      if (except && pop === except) continue;
      pop.hidden = true;
      const btn = pop.closest(".ws-outline-wrap")?.querySelector("[data-ws-outline-toggle]");
      if (btn) {
        btn.setAttribute("aria-expanded", "false");
        btn.classList.remove("is-open");
        if (returnFocus) btn.focus({ preventScroll: true });
      }
    }
  }

  paneEl.addEventListener("click", (e) => {
    const toggle = e.target.closest("[data-ws-outline-toggle]");
    if (toggle) {
      e.stopPropagation();
      const wrap = toggle.closest(".ws-outline-wrap");
      const pop = wrap?.querySelector(".ws-outline-popover");
      if (!pop) return;
      const willOpen = pop.hidden;
      closeAll({ except: willOpen ? pop : null });
      pop.hidden = !willOpen;
      toggle.setAttribute("aria-expanded", String(willOpen));
      toggle.classList.toggle("is-open", willOpen);
      if (willOpen) {
        const first = pop.querySelector(".ws-outline-item");
        first?.focus({ preventScroll: true });
      }
      return;
    }

    const item = e.target.closest("[data-ws-outline-line]");
    if (item) {
      const line = parseInt(item.getAttribute("data-ws-outline-line"), 10);
      closeAll();
      if (line > 0 && onJump) onJump(line);
    }
  });

  paneEl.addEventListener("keydown", (e) => {
    const pop = e.target.closest(".ws-outline-popover");
    if (!pop || pop.hidden) return;
    const items = [...pop.querySelectorAll(".ws-outline-item")];
    if (!items.length) return;
    const curIdx = items.indexOf(document.activeElement);
    if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      closeAll({ returnFocus: true });
    } else if (e.key === "ArrowDown") {
      e.preventDefault();
      items[(curIdx + 1 + items.length) % items.length]?.focus({ preventScroll: true });
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      items[(curIdx - 1 + items.length) % items.length]?.focus({ preventScroll: true });
    } else if (e.key === "Home") {
      e.preventDefault();
      items[0]?.focus({ preventScroll: true });
    } else if (e.key === "End") {
      e.preventDefault();
      items[items.length - 1]?.focus({ preventScroll: true });
    }
  });

  document.addEventListener("pointerdown", (e) => {
    if (!e.target.closest(".ws-outline-wrap")) {
      closeAll();
    }
  });

  return { closeAll };
}
