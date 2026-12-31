/* Pixel mark, loaders, and 24px app icons. Icons follow the brand icon style:
 * 24px grid, 1.8 stroke, round caps and joins, no fill, currentColor. */

export const MARK_SVG = `<svg viewBox="0 0 40 38" width="23" height="22" aria-hidden="true" focusable="false"><rect class="brandmark-mark-bg" width="40" height="38" rx="9"/><g class="brandmark-mark-fg"><path d="M17.9 7.5H22.1V30.5H17.9Z M22.1 16.72H26.3V21.15H22.1Z M13.7 16.72H17.9V21.15H13.7Z M26.3 12.43H30.5V16.85H26.3Z M9.5 12.43H13.7V16.85H9.5Z M26.3 21.15H30.5V25.57H26.3Z M9.5 21.15H13.7V25.57H9.5Z"/></g></svg>`;

const LOADER_SVG = `<svg viewBox="8.5 6.5 23 25" aria-hidden="true"><g class="loader-mark"><rect class="loader-cell" data-cell="0" x="17.9" y="7.5" width="4.2" height="23"/><rect class="loader-cell" data-cell="1" x="9.5" y="12.43" width="4.2" height="4.42"/><rect class="loader-cell" data-cell="2" x="26.3" y="12.43" width="4.2" height="4.42"/><rect class="loader-cell" data-cell="3" x="13.7" y="16.72" width="4.2" height="4.43"/><rect class="loader-cell" data-cell="4" x="22.1" y="16.72" width="4.2" height="4.43"/><rect class="loader-cell" data-cell="5" x="9.5" y="21.15" width="4.2" height="4.42"/><rect class="loader-cell" data-cell="6" x="26.3" y="21.15" width="4.2" height="4.42"/></g></svg>`;

const LOADER_GRID_SVG = `<svg viewBox="8.5 6.5 23 25" aria-hidden="true"><g class="loader-grid"><rect class="loader-px is-mark" data-px="2-0" x="17.9" y="7.5" width="3.9" height="4.3" rx="0.6"/><rect class="loader-px is-mark" data-px="0-1" x="9.5" y="12.1" width="3.9" height="4.3" rx="0.6"/><rect class="loader-px is-mark" data-px="2-1" x="17.9" y="12.1" width="3.9" height="4.3" rx="0.6"/><rect class="loader-px is-mark" data-px="4-1" x="26.3" y="12.1" width="3.9" height="4.3" rx="0.6"/><rect class="loader-px is-mark" data-px="1-2" x="13.7" y="16.7" width="3.9" height="4.3" rx="0.6"/><rect class="loader-px is-mark" data-px="2-2" x="17.9" y="16.7" width="3.9" height="4.3" rx="0.6"/><rect class="loader-px is-mark" data-px="3-2" x="22.1" y="16.7" width="3.9" height="4.3" rx="0.6"/><rect class="loader-px is-mark" data-px="0-3" x="9.5" y="21.3" width="3.9" height="4.3" rx="0.6"/><rect class="loader-px is-mark" data-px="2-3" x="17.9" y="21.3" width="3.9" height="4.3" rx="0.6"/><rect class="loader-px is-mark" data-px="4-3" x="26.3" y="21.3" width="3.9" height="4.3" rx="0.6"/><rect class="loader-px is-mark" data-px="2-4" x="17.9" y="25.9" width="3.9" height="4.3" rx="0.6"/></g></svg>`;

const GRID_VARIANTS = new Set(["fill", "fill-spiral", "fill-rise", "twinkle", "emerge", "emerge-slow", "emerge-drift", "emerge-sparse", "emerge-sparse-fast", "tetris", "tetris-clear"]);

export function loaderHTML(variant = "chase", extra = "loader--sm") {
  const svg = GRID_VARIANTS.has(variant) ? LOADER_GRID_SVG : LOADER_SVG;
  return `<span class="loader loader--${variant}${extra ? " " + extra : ""}" role="status" aria-label="Loading">${svg}</span>`;
}

function icon(paths, cls = "app-icon") {
  return `<svg class="${cls}" viewBox="0 0 24 24" aria-hidden="true" focusable="false">${paths}</svg>`;
}

export const ICONS = {
  chevronDown: icon(`<path d="M6 9l6 6 6-6"/>`),
  chevronUpDown: icon(`<path d="M8 9l4-4 4 4"/><path d="M8 15l4 4 4-4"/>`),
  chevronLeft: icon(`<path d="M15 18l-6-6 6-6"/>`),
  chevronRight: icon(`<path d="M9 6l6 6-6 6"/>`),
  check: icon(`<path d="M5 13l4 4L19 7"/>`),
  send: icon(`<path d="M12 19V5"/><path d="M6 11l6-6 6 6"/>`),
  stop: icon(`<rect x="7" y="7" width="10" height="10" rx="1.5"/>`),
  plus: icon(`<path d="M12 5v14"/><path d="M5 12h14"/>`),
  paperclip: icon(`<path d="M21 11.5l-8.5 8.5a5 5 0 0 1-7.07-7.07l9.2-9.2a3.3 3.3 0 1 1 4.67 4.67l-9.2 9.2a1.65 1.65 0 0 1-2.34-2.34L16 7"/>`),
  wrench: icon(`<path d="M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.1-3.1a5 5 0 0 1-6.9 6.9l-6.6 6.6a2.1 2.1 0 0 1-3-3l6.6-6.6a5 5 0 0 1 6.9-6.9l-3.1 3.1z"/>`),
  sliders: icon(`<path d="M4 6h16"/><circle cx="9" cy="6" r="2"/><path d="M4 12h16"/><circle cx="15" cy="12" r="2"/><path d="M4 18h16"/><circle cx="11" cy="18" r="2"/>`),
  tune: icon(`<path d="M4 8h9"/><path d="M17 8h3"/><circle cx="15" cy="8" r="2"/><path d="M4 16h3"/><path d="M11 16h9"/><circle cx="9" cy="16" r="2"/>`),
  globe: icon(`<circle cx="12" cy="12" r="9"/><path d="M3 12h18"/><path d="M12 3a13.5 13.5 0 0 1 3.6 9 13.5 13.5 0 0 1-3.6 9 13.5 13.5 0 0 1-3.6-9A13.5 13.5 0 0 1 12 3z"/>`),
  sun: icon(`<circle cx="12" cy="12" r="4"/><path d="M12 2v2"/><path d="M12 20v2"/><path d="M4.93 4.93l1.41 1.41"/><path d="M17.66 17.66l1.41 1.41"/><path d="M2 12h2"/><path d="M20 12h2"/><path d="M6.34 17.66l-1.41 1.41"/><path d="M19.07 4.93l-1.41 1.41"/>`),
  moon: icon(`<path d="M20.5 14.5A8.5 8.5 0 0 1 9.5 3.5a8.5 8.5 0 1 0 11 11z"/>`),
  monitor: icon(`<rect x="3" y="4" width="18" height="12" rx="2"/><path d="M8 20h8"/><path d="M12 16v4"/>`),
  copy: icon(`<rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/>`),
  refresh: icon(`<path d="M20 12a8 8 0 1 1-2.34-5.66"/><path d="M20 4v5h-5"/>`),
  externalLink: icon(`<path d="M14 5h5v5"/><path d="M10 14L19 5"/><path d="M19 13v5a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2h5"/>`, "app-icon link-ext"),
  x: icon(`<path d="M6 6l12 12"/><path d="M18 6L6 18"/>`),
  arrowDown: icon(`<path d="M12 5v14"/><path d="M6 13l6 6 6-6"/>`),
  zoomIn: icon(`<circle cx="11" cy="11" r="7"/><path d="M20 20l-4-4"/><path d="M11 8v6"/><path d="M8 11h6"/>`),
  zoomOut: icon(`<circle cx="11" cy="11" r="7"/><path d="M20 20l-4-4"/><path d="M8 11h6"/>`),
  image: icon(`<rect x="3" y="4" width="18" height="16" rx="2"/><circle cx="9" cy="10" r="1.5"/><path d="M21 15l-5-5-8 8"/>`),
  share: icon(`<path d="M12 15V3"/><path d="M7 8l5-5 5 5"/><path d="M4 15v4a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-4"/>`),
  record: icon(`<circle cx="12" cy="12" r="8"/><circle cx="12" cy="12" r="3.5" fill="currentColor" stroke="none"/>`),
  gauge: icon(`<path d="M4.5 16.5a8.5 8.5 0 1 1 15 0"/><path d="M12 12l4-3.5"/><circle cx="12" cy="12" r="1.5" fill="currentColor" stroke="none"/>`),
  folder: icon(`<path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/>`),
  play: icon(`<polygon points="6,4 20,12 6,20"/>`),
  download: icon(`<path d="M12 4v11"/><path d="M7 10l5 5 5-5"/><path d="M4 19h16"/>`),
  clock: icon(`<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>`),
  history: icon(`<path d="M3 12a9 9 0 1 0 3-6.7L3 8"/><path d="M3 3v5h5"/><path d="M12 7v5l3 2"/>`),
  shield: icon(`<path d="M12 3l7 3v6c0 4.5-3 7.5-7 9-4-1.5-7-4.5-7-9V6l7-3z"/>`),
  terminal: icon(`<path d="M5 7l5 5-5 5"/><path d="M12 17h7"/>`),
  file: icon(`<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><path d="M14 2v6h6"/>`),
  pencil: icon(`<path d="M17 3a2.83 2.83 0 1 1 4 4L7.5 20.5 2 22l1.5-5.5z"/>`),
  spark: icon(`<path d="M12 3l2.2 6.8L21 12l-6.8 2.2L12 21l-2.2-6.8L3 12l6.8-2.2L12 3z"/>`),
  search: icon(`<circle cx="11" cy="11" r="7"/><path d="M20 20l-4.2-4.2"/>`),
  list: icon(`<path d="M9 6h11"/><path d="M9 12h11"/><path d="M9 18h11"/><circle cx="4.5" cy="6" r="1" fill="currentColor" stroke="none"/><circle cx="4.5" cy="12" r="1" fill="currentColor" stroke="none"/><circle cx="4.5" cy="18" r="1" fill="currentColor" stroke="none"/>`),
  alertCircle: icon(`<circle cx="12" cy="12" r="9"/><path d="M12 8v4"/><circle cx="12" cy="16" r="0.8" fill="currentColor" stroke="none"/>`),
  lock: icon(`<rect x="5" y="11" width="14" height="9" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/>`),
};
