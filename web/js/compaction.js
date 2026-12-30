/* ============================================================================
 * Token estimation, tool output trimming, and Pi-style context compaction.
 * ============================================================================ */

import { ICONS } from "./icons.js";
import { escapeHTML, renderMarkdown } from "./markdown.js";
import { summarizeToolArgs } from "./tools.js";
import { el, state, scrollToBottom } from "./state.js";

// --- Context compaction (Pi-style) -----------------------------------------

export const COMPACT_TOOL_MAX_CHARS = 2000;

export function formatCompactTokens(n) {
  const v = Math.max(0, Math.round(Number(n) || 0));
  if (v >= 1000) return `${(v / 1000).toFixed(1)}K`;
  return String(v);
}

export function estimateMessageTokens(msg) {
  if (!msg) return 0;
  let chars = 0;
  if (typeof msg.content === "string") {
    chars += msg.content.length;
  } else if (Array.isArray(msg.content)) {
    for (const part of msg.content) {
      if (part?.type === "text" && part.text) chars += part.text.length;
      else if (part?.type === "image_url") chars += 4800;
    }
  }
  if (Array.isArray(msg.tool_calls)) {
    for (const tc of msg.tool_calls) {
      chars += String(tc?.function?.name || "").length + String(tc?.function?.arguments || "").length;
    }
  }
  const divisor = msg.role === "tool" ? 2 : 4;
  return Math.max(1, Math.ceil(chars / divisor)) + 4;
}

export function computeWebReadByteBudget(usedTokens, toolCount = 1) {
  const ctxWin = Math.max(4096, Number(state.contextWindow) || 32768);
  const reserve = Math.min(16384, Math.max(2048, Math.floor(ctxWin * 0.20)));
  const usable = Math.max(0, ctxWin - reserve - Math.max(0, usedTokens));
  const share = Math.max(512, Math.floor(usable / Math.max(4, Math.max(1, toolCount) * 2)));
  const respCap = computeWebToolByteBudget(usedTokens, toolCount);
  const rawBudget = Math.min(share * 2, Math.floor(respCap * 0.62));
  return Math.max(1024, Math.min(50 * 1024, rawBudget));
}

export function computeWebToolByteBudget(usedTokens, toolCount = 1) {
  const ctxWin = Math.max(4096, Number(state.contextWindow) || 32768);
  const reserve = Math.min(16384, Math.max(2048, Math.floor(ctxWin * 0.20)));
  const usable = Math.max(0, ctxWin - reserve - Math.max(0, usedTokens));
  const share = Math.max(768, Math.floor(usable / Math.max(3, Math.max(1, toolCount) * 2)));
  return Math.max(1536, Math.min(80 * 1024, share * 2));
}

export function safeSliceHead(str, maxLen) {
  let out = str.slice(0, maxLen);
  if (out.length > 0) {
    const code = out.charCodeAt(out.length - 1);
    if (code >= 0xD800 && code <= 0xDBFF) out = out.slice(0, -1);
  }
  return out;
}

export function safeSliceTail(str, startIdx) {
  let idx = Math.max(0, startIdx);
  if (idx < str.length) {
    const code = str.charCodeAt(idx);
    if (code >= 0xDC00 && code <= 0xDFFF) idx += 1;
  }
  return str.slice(idx);
}

export function trimWebToolPayload(text, toolName, maxChars) {
  const str = String(text || "");
  const cap = Math.max(512, maxChars);
  if (str.length <= cap) return str;
  let hint = "\n... [tool output trimmed to fit remaining context]";
  if (toolName === "workspace_read_file") {
    hint = "\n... [output trimmed to fit remaining context; call workspace_read_file with offset and limit, or outline: true / workspace_search_files]";
  } else if (toolName === "workspace_search_files") {
    hint = "\n... [search output trimmed to fit remaining context; narrow with path, glob, or files_only: true]";
  } else if (toolName === "workspace_git") {
    hint = "\n... [git output trimmed to fit remaining context; narrow with path, stat: true, or limit]";
  }
  if (toolName === "workspace_read_file") {
    const approxSuffix = `\n[... ${str.length} chars omitted]${hint}`;
    const keep = Math.max(256, cap - approxSuffix.length);
    let cut = safeSliceHead(str, keep);
    const nl = cut.lastIndexOf("\n");
    if (nl > cut.length / 2) cut = cut.slice(0, nl);
    const omitted = Math.max(1, str.length - cut.length);
    return `${cut}\n[... ${omitted} chars omitted]${hint}`;
  }
  // 60/40 head-and-tail truncation for diffs, searches, logs, and web pages.
  const approxMarker = `\n\n[... ${str.length} chars omitted ...]${hint}\n\n`;
  const keepTotal = Math.max(256, cap - approxMarker.length);
  const headBudget = Math.max(128, Math.floor(keepTotal * 0.6));
  const tailBudget = Math.max(96, keepTotal - headBudget);
  let head = safeSliceHead(str, headBudget);
  const hnl = head.lastIndexOf("\n");
  if (hnl > head.length / 2) head = head.slice(0, hnl);
  let tail = safeSliceTail(str, Math.max(head.length, str.length - tailBudget));
  const tnl = tail.indexOf("\n");
  if (tnl >= 0 && tnl < tail.length / 2) tail = tail.slice(tnl + 1);
  const omitted = Math.max(1, str.length - head.length - tail.length);
  return `${head}\n\n[... ${omitted} chars omitted ...]${hint}\n\n${tail}`;
}

export function webToolResponseSucceeded(body) {
  const trimmed = String(body || "").trim();
  if (!trimmed) return false;
  try {
    const parsed = JSON.parse(trimmed);
    if (parsed && typeof parsed === "object") {
      if (typeof parsed.error === "string" && parsed.error.length > 0) return false;
      if (parsed.ok === false || parsed.declined === true) return false;
    }
  } catch {}
  return true;
}

export function microCompactWebMessages(ctxWin, overheadTokens = 0, { keepRecentToolRounds = 2, force = false } = {}) {
  const reserve = Math.min(16384, Math.max(2048, Math.floor(ctxWin * 0.20)));
  const targetMax = Math.max(1024, ctxWin - reserve);
  const extra = Math.max(0, Number(overheadTokens) || 0);
  if (!force && estimateMessagesTokens(state.messages) + extra <= targetMax) return false;

  const responseByCallId = new Map();
  for (let i = 0; i < state.messages.length; i++) {
    const m = state.messages[i];
    if (m?.role === "tool" && m.tool_call_id) {
      responseByCallId.set(m.tool_call_id, m.content);
    }
  }

  const callsById = new Map();
  const latestMutatedByPath = new Map();
  const latestReadByKey = new Map();
  for (let i = 0; i < state.messages.length; i++) {
    const m = state.messages[i];
    if (m?.role !== "assistant" || !Array.isArray(m.tool_calls)) continue;
    for (const tc of m.tool_calls) {
      const name = tc?.function?.name || "";
      let args = {};
      try {
        args = typeof tc?.function?.arguments === "string" ? JSON.parse(tc.function.arguments) : (tc?.function?.arguments || {});
      } catch {}
      const path = typeof args?.path === "string" ? args.path.trim() : "";
      const normPath = path.replace(/\\/g, "/").replace(/^(\.\/)+/, "").toLowerCase();
      const readKey = name === "workspace_read_file" && normPath
        ? `${normPath}#${Number(args.offset) || 1}#${Number(args.limit) || 0}#${args.outline ? 1 : 0}`
        : null;
      const succeeded = tc?.id ? webToolResponseSucceeded(responseByCallId.get(tc.id)) : false;
      if (succeeded) {
        if ((name === "workspace_edit_file" || name === "workspace_write_file" || name === "workspace_edit_document" || name === "render_report") && normPath) {
          latestMutatedByPath.set(normPath, i);
        }
        if (readKey) latestReadByKey.set(readKey, i);
      }
      if (tc?.id) callsById.set(tc.id, { name, path, normPath, readKey });
    }
  }

  // Group contiguous `role === "tool"` messages into tool rounds so parallel tool calls
  // in the newest rounds stay protected together.
  const rounds = [];
  let curRound = null;
  for (let i = 0; i < state.messages.length; i++) {
    if (state.messages[i]?.role === "tool") {
      if (!curRound) {
        curRound = [];
        rounds.push(curRound);
      }
      curRound.push(i);
    } else {
      curRound = null;
    }
  }
  const protectedRoundStart = Math.max(0, rounds.length - Math.max(0, keepRecentToolRounds));
  let changed = false;
  for (let r = 0; r < rounds.length; r++) {
    const isStale = r < protectedRoundStart;
    for (const idx of rounds[r]) {
      const msg = state.messages[idx];
      const body = String(msg?.content || "");
      if (body.length <= 300) continue;
      const meta = callsById.get(msg.tool_call_id);
      const isSuperseded = Boolean(
        meta?.name === "workspace_read_file" && (
          (meta.normPath && (latestMutatedByPath.get(meta.normPath) ?? -1) > idx) ||
          (meta.readKey && (latestReadByKey.get(meta.readKey) ?? -1) > idx)
        )
      );
      const stillOver = force || (estimateMessagesTokens(state.messages) + extra > targetMax);
      if (!isSuperseded && !(isStale && stillOver)) continue;

      const kb = Math.max(1, Math.round(body.length / 1024));
      let stub;
      if (isSuperseded && meta?.path) {
        stub = `[Superseded: ${meta.path} was edited or re-read later in this session]`;
      } else if (msg.name === "workspace_read_file") {
        try {
          const j = JSON.parse(body);
          const fp = j.path || meta?.path || "file";
          stub = (j.startLine && j.endLine && j.totalLines)
            ? `[Cleared earlier read of ${fp} (lines ${j.startLine}-${j.endLine} of ${j.totalLines}, ${kb}KB) to free context; pass offset=${j.startLine} to re-read]`
            : `[Cleared earlier read of ${fp} (${kb}KB) to free context; re-read if needed]`;
        } catch {
          stub = `[Cleared earlier workspace_read_file output (${kb}KB) to free context; re-read if needed]`;
        }
      } else {
        stub = `[Cleared earlier ${msg.name || "tool"} output (${kb}KB) to free context; re-run if needed]`;
      }
      if (stub.length < body.length) {
        state.messages[idx] = { ...msg, content: stub };
        changed = true;
      }
    }
  }
  return changed;
}

export function trimWebOversizedToolMessages(ctxWin, overheadTokens = 0, targetMaxOverride = null) {
  const reserve = Math.min(16384, Math.max(2048, Math.floor(ctxWin * 0.20)));
  const defaultTarget = Math.max(1024, ctxWin - reserve);
  const targetMax = targetMaxOverride != null ? Math.max(1024, Math.min(targetMaxOverride, defaultTarget)) : defaultTarget;
  const extra = Math.max(0, Number(overheadTokens) || 0);
  const toolIndices = [];
  for (let i = 0; i < state.messages.length; i++) {
    if (state.messages[i]?.role === "tool") toolIndices.push(i);
  }
  if (!toolIndices.length) return false;
  // Identify the newest contiguous tool round so parallel calls in the latest round are treated evenly.
  let newestRoundStart = toolIndices[toolIndices.length - 1];
  for (let p = toolIndices.length - 2; p >= 0; p--) {
    if (toolIndices[p] === toolIndices[p + 1] - 1) newestRoundStart = toolIndices[p];
    else break;
  }
  let didTrimAny = false;
  for (let p = 0; p < toolIndices.length; p++) {
    const total = estimateMessagesTokens(state.messages) + extra;
    if (total <= targetMax) break;
    const idx = toolIndices[p];
    const msg = state.messages[idx];
    const isNewest = idx >= newestRoundStart;
    const curToks = estimateMessageTokens(msg);
    const excess = total - targetMax;
    const desiredToks = isNewest ? Math.max(512, curToks - excess - 256) : Math.min(curToks, 320);
    if (desiredToks >= curToks) continue;
    const trimmed = trimWebToolPayload(msg.content, msg.name || "", Math.max(512, desiredToks * 2));
    if (trimmed.length < String(msg.content || "").length) {
      state.messages[idx] = { ...msg, content: trimmed };
      didTrimAny = true;
    }
  }
  return didTrimAny;
}

export function estimateMessagesTokens(list) {
  return (list || []).reduce((acc, m) => acc + estimateMessageTokens(m), 0);
}

export function extractWebFileOps(messages, prevRead = [], prevModified = []) {
  const read = new Set(prevRead);
  const modified = new Set(prevModified);
  for (const m of messages || []) {
    if (m.role !== "assistant" || !Array.isArray(m.tool_calls)) continue;
    for (const tc of m.tool_calls) {
      const name = tc?.function?.name || "";
      let args = {};
      try {
        args = typeof tc?.function?.arguments === "string" ? JSON.parse(tc.function.arguments) : (tc?.function?.arguments || {});
      } catch {}
      const path = typeof args?.path === "string" ? args.path.trim() : "";
      if (!path) continue;
      if (name === "workspace_read_file" || name === "workspace_list_files") read.add(path);
      else if (name === "workspace_edit_file" || name === "workspace_write_file" || name === "workspace_edit_document" || name === "render_report") modified.add(path);
    }
  }
  const readFiles = [...read].filter((f) => !modified.has(f)).sort();
  const modifiedFiles = [...modified].sort();
  return { readFiles, modifiedFiles };
}

export function extractMessageText(content) {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    return content
      .map((part) => (part && typeof part === "object" && part.type === "text" && typeof part.text === "string") ? part.text : "")
      .filter(Boolean)
      .join("\n");
  }
  return "";
}

export function serializeMessagesForCompaction(messages, maxChars = 48000) {
  const parts = [];
  for (const m of messages || []) {
    if (m.role === "system") continue;
    if (m.role === "user") {
      const text = extractMessageText(m.content).trim();
      if (text) parts.push(`[User]: ${text}`);
    } else if (m.role === "assistant") {
      const text = extractMessageText(m.content).trim();
      if (text) parts.push(`[Assistant]: ${text}`);
      if (Array.isArray(m.tool_calls) && m.tool_calls.length) {
        const calls = m.tool_calls.map((tc) => `${tc.function?.name || "tool"}(${summarizeToolArgs(tc.function?.arguments)})`).join("; ");
        parts.push(`[Assistant tool calls]: ${calls}`);
      }
    } else if (m.role === "tool") {
      const raw = String(m.content || "").trim();
      let body = raw;
      if (raw.length > COMPACT_TOOL_MAX_CHARS) {
        const headChars = Math.max(128, Math.floor((COMPACT_TOOL_MAX_CHARS - 48) * 0.6));
        const tailChars = Math.max(64, (COMPACT_TOOL_MAX_CHARS - 48) - headChars);
        const omitted = Math.max(1, raw.length - headChars - tailChars);
        body = `${safeSliceHead(raw, headChars)}\n\n[... ${omitted} more characters truncated]\n\n${safeSliceTail(raw, raw.length - tailChars)}`;
      }
      const label = m.name ? `[Tool result (${m.name})]` : "[Tool result]";
      parts.push(`${label}: ${body}`);
    }
  }
  const joined = parts.join("\n\n");
  if (joined.length <= maxChars) return joined;
  return `[... ${joined.length - maxChars} earlier characters omitted ...]\n\n${safeSliceTail(joined, joined.length - maxChars)}`;
}

export function stripFileOpsXML(text) {
  return String(text || "")
    .replace(/\s*<read-files>[\s\S]*?<\/read-files>/g, "")
    .replace(/\s*<modified-files>[\s\S]*?<\/modified-files>/g, "")
    .trim();
}

export function appendCompactionCard(info, insertBeforeEl = null) {
  const thread = el("thread");
  if (!thread) return;
  const card = document.createElement("div");
  card.className = "compaction-card";
  card.dataset.open = "false";
  const msPart = typeof info.elapsedMs === "number" && info.elapsedMs > 0
    ? ` · ${info.elapsedMs < 1000 ? `${Math.max(1, Math.round(info.elapsedMs))}ms` : `${(info.elapsedMs / 1000).toFixed(1)}s`}`
    : "";
  const label = `Compacted context · ${formatCompactTokens(info.tokensBefore)} -> ${formatCompactTokens(info.tokensAfter)} tokens${msPart}`;
  card.innerHTML =
    `<button class="compaction-toggle" type="button" aria-expanded="false">` +
      `<span class="compaction-label">${escapeHTML(label)}</span>` +
      `<span class="compaction-chevron">${ICONS.chevronRight}</span>` +
    `</button>` +
    `<div class="compaction-body md">${renderMarkdown(info.summary)}</div>`;
  const btn = card.querySelector(".compaction-toggle");
  btn.addEventListener("click", () => {
    const next = card.dataset.open !== "true";
    card.dataset.open = String(next);
    btn.setAttribute("aria-expanded", String(next));
  });
  if (insertBeforeEl && insertBeforeEl.parentNode === thread) {
    thread.insertBefore(card, insertBeforeEl);
  } else {
    thread.appendChild(card);
  }
  scrollToBottom();
}
