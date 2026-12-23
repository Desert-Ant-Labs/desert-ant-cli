import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

export const PROVIDER_ID = "desert-ant";
export const PROVIDER_NAME = "Desert Ant";
export const DEFAULT_PORT = 11437;
export const FALLBACK_PORTS = [11437, 8080];
export const DEFAULT_CONTEXT_WINDOW = 32768;
export const DEFAULT_PROBE_TIMEOUT_MS = 1500;
const CONTEXT_SAFETY_HEADROOM = 16;

export const DEFAULT_COMPAT = Object.freeze({
	supportsStore: false,
	supportsDeveloperRole: false,
	supportsReasoningEffort: false,
	supportsUsageInStreaming: true,
	supportsStrictMode: false,
	maxTokensField: "max_tokens",
});

/**
 * Expand a leading `~` or `~/` to the user's home directory.
 * @param {string} value
 * @param {string} [homeDir]
 * @returns {string}
 */
export function expandHomePath(value, homeDir = os.homedir()) {
	if (value === "~") return homeDir;
	if (value.startsWith("~/") || value.startsWith("~\\")) {
		return path.join(homeDir, value.slice(2));
	}
	return value;
}

/**
 * Resolve the server registry directory used by `da serve` (`~/.cache/desert-ant/servers` or `$DESERTANT_CACHE/servers`).
 * @param {NodeJS.ProcessEnv} [env]
 * @param {string} [homeDir]
 * @returns {string}
 */
export function getServerRegistryDir(env = process.env, homeDir = os.homedir()) {
	const rawCache = env.DESERTANT_CACHE?.trim();
	const baseDir = rawCache
		? path.resolve(expandHomePath(rawCache, homeDir))
		: path.join(homeDir, ".cache", "desert-ant");
	return path.join(baseDir, "servers");
}

/**
 * Resolve Pi's active agent config directory (`--agent-dir`, `PI_CODING_AGENT_DIR`, or `~/.pi/agent`).
 * @param {NodeJS.ProcessEnv} [env]
 * @param {string} [homeDir]
 * @param {string[]} [argv]
 * @returns {string}
 */
export function getAgentDir(env = process.env, homeDir = os.homedir(), argv = process.argv) {
	for (let i = 0; i < argv.length; i++) {
		const arg = argv[i];
		if (arg === "--agent-dir" && i + 1 < argv.length && argv[i + 1].trim()) {
			return path.resolve(expandHomePath(argv[i + 1].trim(), homeDir));
		}
		if (arg.startsWith("--agent-dir=")) {
			const val = arg.slice("--agent-dir=".length).trim();
			if (val) return path.resolve(expandHomePath(val, homeDir));
		}
	}
	const raw = env.PI_CODING_AGENT_DIR?.trim();
	if (raw) return path.resolve(expandHomePath(raw, homeDir));
	return path.join(homeDir, ".pi", "agent");
}

/**
 * Check whether a numeric process ID is currently alive.
 * @param {unknown} pid
 * @param {(pid: number, signal: number) => boolean | void} [killFn]
 * @returns {boolean}
 */
export function isProcessAlive(pid, killFn = process.kill) {
	if (typeof pid !== "number" || !Number.isSafeInteger(pid) || pid <= 0) {
		return false;
	}
	try {
		killFn(pid, 0);
		return true;
	} catch (error) {
		return error?.code === "EPERM";
	}
}

/**
 * Validate and normalize an HTTP/HTTPS server base URL (stripping trailing slashes and `/v1`).
 * Rejects non-HTTP schemes, control characters, and embedded credentials.
 * @param {unknown} raw
 * @returns {string | null}
 */
export function normalizeBaseUrl(raw) {
	if (typeof raw !== "string") return null;
	const trimmed = raw.trim();
	if (!trimmed || /[\u0000-\u001f\u007f\s]/.test(trimmed)) return null;
	const withScheme = trimmed.includes("://") ? trimmed : `http://${trimmed}`;
	let parsed;
	try {
		parsed = new URL(withScheme);
	} catch {
		return null;
	}
	if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
	if (parsed.username || parsed.password) return null;
	if (!parsed.hostname) return null;

	let pathname = parsed.pathname.replace(/\/+$/, "");
	if (pathname.endsWith("/v1")) {
		pathname = pathname.slice(0, -3).replace(/\/+$/, "");
	}
	return `${parsed.origin}${pathname}`;
}

/**
 * Parse a dotted-quad IPv4 address or IPv6-mapped IPv4 address into 4 octets, or null.
 * @param {string} hostname
 * @returns {[number, number, number, number] | null}
 */
function extractIpv4Octets(hostname) {
	const dottedMatch = hostname.match(/^(?:::ffff:)?(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
	if (dottedMatch) {
		const octets = dottedMatch.slice(1).map(Number);
		if (octets.every((n) => Number.isInteger(n) && n >= 0 && n <= 255)) {
			return /** @type {[number, number, number, number]} */ (octets);
		}
		return null;
	}
	// WHATWG URL normalizes IPv6-mapped IPv4 like [::ffff:127.0.0.1] to ::ffff:7f00:1.
	const hexMappedMatch = hostname.match(/^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/);
	if (hexMappedMatch) {
		const hi = Number.parseInt(hexMappedMatch[1], 16);
		const lo = Number.parseInt(hexMappedMatch[2], 16);
		return [(hi >> 8) & 0xff, hi & 0xff, (lo >> 8) & 0xff, lo & 0xff];
	}
	return null;
}

/**
 * Return true when a URL points to a loopback host (localhost, 127.0.0.0/8, or ::1).
 * @param {string} rawUrl
 * @returns {boolean}
 */
export function isLoopbackUrl(rawUrl) {
	let parsed;
	try {
		parsed = new URL(rawUrl);
	} catch {
		return false;
	}
	const hostname = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, "");
	if (hostname === "localhost" || hostname.endsWith(".localhost") || hostname === "::1") {
		return true;
	}
	const ipv4 = extractIpv4Octets(hostname);
	return Boolean(ipv4 && ipv4[0] === 127);
}

/**
 * Return true when a URL host is safe for automatic probing from `~/.cache/desert-ant/servers/*.json`:
 * loopback, RFC1918 private LAN, or Tailscale (`100.64.0.0/10` / `fd7a:115c:a1e0::/48`).
 * @param {string} rawUrl
 * @returns {boolean}
 */
export function isAllowedAutoProbeUrl(rawUrl) {
	if (isLoopbackUrl(rawUrl)) return true;
	let parsed;
	try {
		parsed = new URL(rawUrl);
	} catch {
		return false;
	}
	const hostname = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, "");
	if (hostname.startsWith("fd7a:115c:a1e0:")) return true;
	const ipv4 = extractIpv4Octets(hostname);
	if (!ipv4) return false;
	const [a, b] = ipv4;
	if (a === 10) return true;
	if (a === 172 && b >= 16 && b <= 31) return true;
	if (a === 192 && b === 168) return true;
	if (a === 100 && b >= 64 && b <= 127) return true;
	return false;
}

/**
 * Parse a server registry JSON object into a validated record.
 * @param {unknown} parsed
 * @returns {{ pid: number, url: string, directURL: string, bindHost: string, port: number, model: string, edition: string, contextWindow: number, startedAt: string } | null}
 */
function parseServerRecord(parsed) {
	if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null;
	const pid = parsed.pid;
	if (typeof pid !== "number" || !Number.isSafeInteger(pid) || pid <= 0) return null;

	const directURL = normalizeBaseUrl(parsed.directURL);
	const url = normalizeBaseUrl(parsed.url) ?? directURL;
	if (!url && !directURL) return null;

	return {
		pid,
		url: url ?? directURL,
		directURL: directURL ?? url,
		bindHost: typeof parsed.bindHost === "string" ? parsed.bindHost : "127.0.0.1",
		port: typeof parsed.port === "number" && Number.isSafeInteger(parsed.port) ? parsed.port : 0,
		model: typeof parsed.model === "string" ? parsed.model : "",
		edition: typeof parsed.edition === "string" ? parsed.edition : "",
		contextWindow: positiveInt(parsed.contextWindow) ?? 0,
		startedAt: typeof parsed.startedAt === "string" ? parsed.startedAt : "",
	};
}

/**
 * Read active `da serve` records from the server registry directory, filtering out dead PIDs.
 * @param {string} [registryDir]
 * @param {{ killFn?: typeof process.kill }} [options]
 */
export function readServerRecords(registryDir = getServerRegistryDir(), options = {}) {
	const killFn = options.killFn ?? process.kill;
	let entries;
	try {
		entries = fs.readdirSync(registryDir, { withFileTypes: true });
	} catch {
		return [];
	}

	const records = [];
	for (const entry of entries) {
		if (!entry.name.endsWith(".json")) continue;
		if (entry.isSymbolicLink() || entry.isDirectory()) continue;
		const filePath = path.join(registryDir, entry.name);
		let raw;
		try {
			const stat = fs.lstatSync(filePath);
			if (!stat.isFile() || stat.isSymbolicLink()) continue;
			raw = fs.readFileSync(filePath, "utf8");
		} catch {
			continue;
		}
		let parsed;
		try {
			parsed = JSON.parse(raw);
		} catch {
			continue;
		}
		const record = parseServerRecord(parsed);
		if (!record) continue;
		if (entry.name !== `${record.pid}.json`) continue;
		if (!isProcessAlive(record.pid, killFn)) continue;
		records.push(record);
	}

	records.sort((a, b) => {
		if (a.startedAt !== b.startedAt) return b.startedAt.localeCompare(a.startedAt);
		return b.pid - a.pid;
	});
	return records;
}

/**
 * Read the server registry record for one specific child PID.
 * @param {string} registryDir
 * @param {number} pid
 */
export function readServerRecordForPid(registryDir, pid) {
	if (!Number.isSafeInteger(pid) || pid <= 0) return null;
	const filePath = path.join(registryDir, `${pid}.json`);
	try {
		const stat = fs.lstatSync(filePath);
		if (!stat.isFile() || stat.isSymbolicLink()) return null;
		const parsed = JSON.parse(fs.readFileSync(filePath, "utf8"));
		const record = parseServerRecord(parsed);
		if (!record || record.pid !== pid) return null;
		return record;
	} catch {
		return null;
	}
}

/**
 * Combine an optional caller AbortSignal with a timeout AbortSignal.
 * @param {number} timeoutMs
 * @param {AbortSignal} [signal]
 */
function buildRequestSignal(timeoutMs, signal) {
	const timeoutSignal = AbortSignal.timeout(Math.max(100, timeoutMs));
	if (!signal) return timeoutSignal;
	return AbortSignal.any([signal, timeoutSignal]);
}

/**
 * Probe `GET /health` on a candidate server URL.
 * @param {string} baseUrl
 * @param {{ timeoutMs?: number, requireHeader?: boolean, signal?: AbortSignal, fetchImpl?: typeof fetch }} [options]
 */
export async function probeHealth(baseUrl, options = {}) {
	const {
		timeoutMs = DEFAULT_PROBE_TIMEOUT_MS,
		requireHeader = true,
		signal,
		fetchImpl = globalThis.fetch,
	} = options;
	const normalized = normalizeBaseUrl(baseUrl);
	if (!normalized || typeof fetchImpl !== "function") return null;

	try {
		const res = await fetchImpl(`${normalized}/health`, {
			method: "GET",
			headers: { Accept: "application/json" },
			redirect: "error",
			signal: buildRequestSignal(timeoutMs, signal),
		});
		if (!res.ok) return null;
		if (requireHeader && res.headers?.get?.("x-desert-ant-server") !== "1") {
			return null;
		}
		const body = await res.json();
		if (!body || typeof body !== "object" || Array.isArray(body)) return null;
		if (String(body.status ?? "").toLowerCase() !== "ok") return null;
		return body;
	} catch {
		return null;
	}
}

/**
 * Fetch available models from `GET /v1/models`.
 * @param {string} baseUrl
 * @param {{ timeoutMs?: number, signal?: AbortSignal, fetchImpl?: typeof fetch }} [options]
 */
export async function fetchModels(baseUrl, options = {}) {
	const {
		timeoutMs = DEFAULT_PROBE_TIMEOUT_MS,
		signal,
		fetchImpl = globalThis.fetch,
	} = options;
	const normalized = normalizeBaseUrl(baseUrl);
	if (!normalized || typeof fetchImpl !== "function") return [];

	try {
		const res = await fetchImpl(`${normalized}/v1/models`, {
			method: "GET",
			headers: { Accept: "application/json" },
			redirect: "error",
			signal: buildRequestSignal(timeoutMs, signal),
		});
		if (!res.ok) return [];
		const body = await res.json();
		return Array.isArray(body?.data) ? body.data : [];
	} catch {
		return [];
	}
}

/**
 * Return a positive truncated integer or null.
 * @param {unknown} value
 * @returns {number | null}
 */
export function positiveInt(value) {
	if (typeof value !== "number" || !Number.isFinite(value) || value <= 0) return null;
	return Math.trunc(value);
}

/**
 * Match `LLMRuntime.usableContextBudget` headroom so max_tokens stays inside KV capacity.
 * @param {number} contextWindow
 * @returns {number}
 */
export function usableContextBudget(contextWindow) {
	if (contextWindow > 64) return contextWindow - CONTEXT_SAFETY_HEADROOM;
	return Math.max(1, contextWindow);
}

/**
 * Match `HarnessConfig.configurePi` reasoning detection for Desert Ant open-weight families.
 * @param {string} modelId
 * @returns {boolean}
 */
export function inferReasoning(modelId) {
	const lower = String(modelId || "").toLowerCase();
	return (
		lower.includes("qwen") ||
		lower.includes("gemma") ||
		lower.includes("inkling") ||
		lower.includes("glimmer")
	);
}

/**
 * Sanitize input modality lists to Pi's supported values.
 * @param {unknown} rawInput
 * @returns {("text" | "image")[]}
 */
function sanitizeInputModalities(rawInput) {
	if (!Array.isArray(rawInput)) return ["text"];
	const valid = rawInput.filter((item) => item === "text" || item === "image");
	return valid.length > 0 ? valid : ["text"];
}

/**
 * Convert `GET /v1/models` entries and `/health` metadata into Pi `ProviderChatModelConfig` entries.
 * @param {Array<Record<string, unknown>>} rawModels
 * @param {Record<string, unknown> | null | undefined} health
 * @param {string} baseUrl
 */
export function toPiModels(rawModels, health, baseUrl) {
	const normalized = normalizeBaseUrl(baseUrl);
	if (!normalized) return [];
	const apiBaseUrl = `${normalized}/v1`;
	const healthContext = positiveInt(health?.context_window);
	const seen = new Set();
	const models = [];

	const addEntry = (entry) => {
		const rawId = typeof entry?.id === "string" ? entry.id.trim() : "";
		if (!rawId || seen.has(rawId)) return;
		seen.add(rawId);

		const contextWindow =
			positiveInt(entry.context_window) ??
			positiveInt(entry.max_model_len) ??
			positiveInt(entry.meta?.n_ctx) ??
			healthContext ??
			DEFAULT_CONTEXT_WINDOW;
		const reportedMaxTokens = positiveInt(entry.max_tokens);
		const maxTokens = Math.min(contextWindow, reportedMaxTokens ?? usableContextBudget(contextWindow));
		const displayName =
			typeof entry.display_name === "string" && entry.display_name.trim()
				? entry.display_name.trim()
				: rawId;
		const reasoning = typeof entry.reasoning === "boolean" ? entry.reasoning : inferReasoning(rawId);

		models.push({
			type: "chat",
			id: rawId,
			name: `${displayName} (local)`,
			api: "openai-completions",
			baseUrl: apiBaseUrl,
			reasoning,
			input: sanitizeInputModalities(entry.input),
			cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
			contextWindow,
			maxTokens,
			compat: { ...DEFAULT_COMPAT },
		});
	};

	if (Array.isArray(rawModels)) {
		for (const entry of rawModels) {
			if (entry && typeof entry === "object") addEntry(entry);
		}
	}

	if (models.length === 0 && typeof health?.model === "string" && health.model.trim()) {
		addEntry({
			id: health.model.trim(),
			context_window: healthContext ?? DEFAULT_CONTEXT_WINDOW,
		});
	}

	return models;
}

/**
 * Inspect an already-reachable `da serve` endpoint and build the discovered server snapshot.
 * @param {string} baseUrl
 * @param {{ displayUrl?: string, pid?: number | null, source: string, requireHeader?: boolean, timeoutMs?: number, signal?: AbortSignal, fetchImpl?: typeof fetch }} options
 */
export async function inspectServer(baseUrl, options) {
	const normalized = normalizeBaseUrl(baseUrl);
	if (!normalized) return null;
	const health = await probeHealth(normalized, {
		timeoutMs: options.timeoutMs,
		requireHeader: options.requireHeader ?? true,
		signal: options.signal,
		fetchImpl: options.fetchImpl,
	});
	if (!health) return null;
	const rawModels = await fetchModels(normalized, {
		timeoutMs: options.timeoutMs,
		signal: options.signal,
		fetchImpl: options.fetchImpl,
	});
	const piModels = toPiModels(rawModels, health, normalized);
	return {
		url: normalized,
		displayUrl: options.displayUrl ?? normalized,
		pid: options.pid ?? null,
		health,
		rawModels,
		piModels,
		source: options.source,
	};
}

/**
 * Discover a running `da serve` instance:
 * 1. Explicit `DESERTANT_SERVER_URL` or `DESERTANT_BASE_URL`
 * 2. Live records in `~/.cache/desert-ant/servers/*.json` (alive PIDs only, newest first)
 * 3. Loopback fallbacks `http://127.0.0.1:11437`, then `http://127.0.0.1:8080`
 *
 * @param {{ env?: NodeJS.ProcessEnv, registryDir?: string, fallbackPorts?: number[], timeoutMs?: number, signal?: AbortSignal, fetchImpl?: typeof fetch, killFn?: typeof process.kill, allowNetwork?: boolean }} [options]
 */
export async function discoverRunningServer(options = {}) {
	const env = options.env ?? process.env;
	const registryDir = options.registryDir ?? getServerRegistryDir(env);
	const fallbackPorts = options.fallbackPorts ?? FALLBACK_PORTS;
	const timeoutMs = options.timeoutMs ?? DEFAULT_PROBE_TIMEOUT_MS;
	const signal = options.signal;
	const fetchImpl = options.fetchImpl ?? globalThis.fetch;
	const killFn = options.killFn ?? process.kill;
	const allowNetwork = options.allowNetwork !== false;

	const explicitRaw = env.DESERTANT_SERVER_URL?.trim() || env.DESERTANT_BASE_URL?.trim();
	if (explicitRaw) {
		const explicitUrl = normalizeBaseUrl(explicitRaw);
		if (!explicitUrl) {
			return { explicit: true, url: explicitRaw, unreachable: true };
		}
		if (!allowNetwork && !isLoopbackUrl(explicitUrl)) {
			return { explicit: true, url: explicitUrl, unreachable: true };
		}
		const found = await inspectServer(explicitUrl, {
			displayUrl: explicitUrl,
			pid: null,
			source: "env",
			requireHeader: false,
			timeoutMs,
			signal,
			fetchImpl,
		});
		if (found) return { ...found, explicit: true };
		return { explicit: true, url: explicitUrl, unreachable: true };
	}

	const probed = new Set();
	const records = readServerRecords(registryDir, { killFn });
	for (const record of records) {
		const candidates = [record.directURL, record.url].filter(Boolean);
		for (const candidate of candidates) {
			if (!isAllowedAutoProbeUrl(candidate)) continue;
			if (!allowNetwork && !isLoopbackUrl(candidate)) continue;
			if (probed.has(candidate)) continue;
			probed.add(candidate);
			if (signal?.aborted) return null;
			const found = await inspectServer(candidate, {
				displayUrl: record.url || candidate,
				pid: record.pid,
				source: "registry",
				requireHeader: true,
				timeoutMs,
				signal,
				fetchImpl,
			});
			if (found) return found;
		}
	}

	for (const port of fallbackPorts) {
		if (!Number.isSafeInteger(port) || port <= 0 || port > 65535) continue;
		const candidate = `http://127.0.0.1:${port}`;
		if (probed.has(candidate)) continue;
		probed.add(candidate);
		if (signal?.aborted) return null;
		const found = await inspectServer(candidate, {
			displayUrl: candidate,
			pid: null,
			source: "fallback",
			requireHeader: true,
			timeoutMs: Math.min(timeoutMs, 800),
			signal,
			fetchImpl,
		});
		if (found) return found;
	}

	return null;
}

/**
 * Return true when `<agentDir>/models.json` already defines the given provider (for example via `da serve --configure-pi`).
 * @param {string} [agentDir]
 * @param {string} [providerId]
 * @returns {boolean}
 */
export function hasModelsJsonProvider(agentDir = getAgentDir(), providerId = PROVIDER_ID) {
	const modelsPath = path.join(agentDir, "models.json");
	try {
		const parsed = JSON.parse(fs.readFileSync(modelsPath, "utf8"));
		const provider = parsed?.providers?.[providerId];
		return Boolean(provider && typeof provider === "object" && !Array.isArray(provider));
	} catch {
		return false;
	}
}
