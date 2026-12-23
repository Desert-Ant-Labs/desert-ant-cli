import { execFile, spawn } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { promisify } from "node:util";
import {
	DEFAULT_PORT,
	discoverRunningServer,
	expandHomePath,
	getServerRegistryDir,
	inspectServer,
	isAllowedAutoProbeUrl,
	isProcessAlive,
	readServerRecordForPid,
	readServerRecords,
} from "./discovery.js";

const execFileAsync = promisify(execFile);

const DEFAULT_START_TIMEOUT_MS = 45_000;
const POLL_INTERVAL_MS = 250;
const SHUTDOWN_GRACE_MS = 3_000;
const MAX_STDERR_BYTES = 2048;

const FALSEY_ENV_VALUES = new Set(["0", "false", "off", "no", "never"]);
const TRUTHY_ENV_VALUES = new Set(["1", "true", "on", "yes", "always"]);
const READ_ONLY_CLI_FLAGS = new Set(["--list-models", "--help", "-h", "--version", "-v"]);

/**
 * Validate a model ID or local `.antk` path so it cannot inject CLI flags or control characters.
 * @param {unknown} value
 * @returns {boolean}
 */
export function isValidModelSpec(value) {
	if (typeof value !== "string") return false;
	const trimmed = value.trim();
	if (!trimmed || trimmed.length > 256) return false;
	if (trimmed.startsWith("-")) return false;
	if (/[\u0000-\u001f\u007f]/.test(trimmed)) return false;
	return true;
}

/**
 * Validate a `--context` value (`auto`, `max`, `32k`, `128k`, `1m`, or positive integer).
 * @param {unknown} value
 * @returns {boolean}
 */
export function isValidContextValue(value) {
	if (typeof value !== "string") return false;
	const trimmed = value.trim();
	return /^(auto|max|[1-9][0-9]*[kmKM]?)$/.test(trimmed);
}

/**
 * Validate a `--edition` value (`silver` or `standard`).
 * @param {unknown} value
 * @returns {boolean}
 */
export function isValidEditionValue(value) {
	return value === "silver" || value === "standard";
}

/**
 * Parse a port number in `1..65535`, returning null if invalid.
 * @param {unknown} value
 * @returns {number | null}
 */
export function parsePort(value) {
	const num = typeof value === "number" ? value : Number(String(value ?? "").trim());
	if (!Number.isSafeInteger(num) || num < 1 || num > 65535) return null;
	return num;
}

/**
 * Return true when a path points to an executable file.
 * @param {string} candidate
 * @param {NodeJS.Platform} [platform]
 * @returns {boolean}
 */
function isExecutableFile(candidate, platform = process.platform) {
	try {
		const stat = fs.statSync(candidate);
		if (!stat.isFile()) return false;
		fs.accessSync(candidate, platform === "win32" ? fs.constants.F_OK : fs.constants.X_OK);
		return true;
	} catch {
		return false;
	}
}

/**
 * Locate the installed `da` or `desertant` CLI binary without invoking a shell.
 * @param {NodeJS.ProcessEnv} [env]
 * @param {string} [homeDir]
 * @param {NodeJS.Platform} [platform]
 * @returns {string | null}
 */
export function findDaBinary(env = process.env, homeDir = os.homedir(), platform = process.platform) {
	const explicit = env.DESERTANT_BIN?.trim();
	if (explicit) {
		const resolved = path.resolve(expandHomePath(explicit, homeDir));
		return isExecutableFile(resolved, platform) ? resolved : null;
	}

	const names = platform === "win32" ? ["da.exe", "desertant.exe"] : ["da", "desertant"];
	const searchDirs = [];
	const pathValue = env.PATH ?? (platform === "win32" ? env.Path : undefined);
	if (pathValue) {
		const sep = platform === "win32" ? ";" : path.delimiter;
		for (const segment of pathValue.split(sep)) {
			if (segment.trim()) searchDirs.push(segment.trim());
		}
	}
	if (platform === "win32") {
		if (env.DESERTANT_HOME?.trim()) {
			searchDirs.push(env.DESERTANT_HOME.trim());
		}
		if (env.LOCALAPPDATA?.trim()) {
			searchDirs.push(path.join(env.LOCALAPPDATA.trim(), "Programs", "desertant"));
		}
		searchDirs.push(path.join(homeDir, "scoop", "shims"));
	} else {
		searchDirs.push(
			path.join(homeDir, ".local", "bin"),
			"/opt/homebrew/bin",
			"/usr/local/bin",
			"/usr/bin",
		);
	}

	const seen = new Set();
	for (const dir of searchDirs) {
		const resolvedDir = path.resolve(expandHomePath(dir, homeDir));
		if (seen.has(resolvedDir)) continue;
		seen.add(resolvedDir);
		for (const name of names) {
			const fullPath = path.join(resolvedDir, name);
			if (isExecutableFile(fullPath, platform)) return fullPath;
		}
	}
	return null;
}

/**
 * Read the `"serve"` object from `~/.config/desertant/config.json` (or `%APPDATA%\desertant\config.json` on Windows).
 * @param {NodeJS.ProcessEnv} [env]
 * @param {string} [homeDir]
 * @returns {Record<string, unknown>}
 */
export function readServeConfig(env = process.env, homeDir = env.HOME?.trim() || os.homedir()) {
	const configDir =
		process.platform === "win32" && env.APPDATA
			? path.join(env.APPDATA, "desertant")
			: path.join(homeDir, ".config", "desertant");
	const configPath = path.join(configDir, "config.json");
	try {
		const parsed = JSON.parse(fs.readFileSync(configPath, "utf8"));
		const serve = parsed?.serve;
		return serve && typeof serve === "object" && !Array.isArray(serve) ? serve : {};
	} catch {
		return {};
	}
}

/**
 * Query locally cached LLM models from `da models --group llm --json` (no network, no download).
 * @param {string} daBin
 * @param {{ timeoutMs?: number, env?: NodeJS.ProcessEnv, execFileFn?: typeof execFileAsync }} [options]
 * @returns {Promise<Array<{ id: string, name: string }>>}
 */
export async function listCachedModels(daBin, options = {}) {
	const timeoutMs = options.timeoutMs ?? 5000;
	const env = options.env ?? process.env;
	const execFn = options.execFileFn ?? execFileAsync;

	try {
		const { stdout } = await execFn(daBin, ["models", "--group", "llm", "--json"], {
			timeout: timeoutMs,
			env,
			maxBuffer: 2 * 1024 * 1024,
			windowsHide: true,
		});
		const parsed = JSON.parse(stdout);
		if (!Array.isArray(parsed)) return [];
		const cached = [];
		for (const item of parsed) {
			if (!item || typeof item !== "object") continue;
			if (item.runnableHere === false) continue;
			const hasWeights = Boolean(item.localPath || item.silverPath || item.standardPath);
			if (!hasWeights) continue;
			const id = typeof item.id === "string" ? item.id.trim() : "";
			if (!isValidModelSpec(id)) continue;
			cached.push({
				id,
				name: typeof item.name === "string" && item.name.trim() ? item.name.trim() : id,
			});
		}
		return cached;
	} catch {
		return [];
	}
}

/**
 * Decide whether the extension should auto-start `da serve` during Pi startup.
 * Respects explicit `DESERTANT_PI_AUTOSTART` / `DESERTANT_AUTOSTART` overrides and skips
 * auto-starting when Pi was invoked explicitly for a different provider (for example `--provider anthropic`).
 *
 * @param {{ env?: NodeJS.ProcessEnv, argv?: string[] }} [options]
 * @returns {boolean}
 */
export function shouldAutoStart(options = {}) {
	const env = options.env ?? process.env;
	const argv = options.argv ?? process.argv;

	for (const arg of argv) {
		if (arg === "--") break;
		if (READ_ONLY_CLI_FLAGS.has(arg) || arg.startsWith("--list-models=")) {
			return false;
		}
	}

	const rawFlag = (env.DESERTANT_PI_AUTOSTART ?? env.DESERTANT_AUTOSTART)?.trim().toLowerCase();
	if (rawFlag !== undefined && rawFlag !== "") {
		if (FALSEY_ENV_VALUES.has(rawFlag)) return false;
		if (TRUTHY_ENV_VALUES.has(rawFlag)) return true;
	}

	let cliProvider = null;
	let cliModel = null;
	for (let i = 0; i < argv.length; i++) {
		const arg = argv[i];
		if (arg === "--provider" && i + 1 < argv.length) {
			cliProvider = argv[++i];
		} else if (arg.startsWith("--provider=")) {
			cliProvider = arg.slice("--provider=".length);
		} else if (arg === "--model" && i + 1 < argv.length) {
			cliModel = argv[++i];
		} else if (arg.startsWith("--model=")) {
			cliModel = arg.slice("--model=".length);
		}
	}

	if (cliProvider && cliProvider.trim() && cliProvider.trim() !== "desert-ant") {
		return false;
	}
	if (!cliProvider && cliModel && cliModel.includes("/")) {
		const modelProvider = cliModel.split("/")[0].trim();
		if (modelProvider && modelProvider !== "desert-ant") {
			return false;
		}
	}

	return true;
}

/**
 * Resolve which cached model to serve during auto-start.
 * Returns null if no local cached model is available (never triggers an unexpected download on startup).
 * @param {{ daBin: string, requestedModel?: string, env?: NodeJS.ProcessEnv, serveConfig?: Record<string, unknown>, cachedModels?: Array<{ id: string, name: string }>, allowUncachedExplicit?: boolean }} options
 */
export async function resolveAutoStartModel(options) {
	const env = options.env ?? process.env;
	const serveConfig = options.serveConfig ?? readServeConfig(env);
	const cachedModels = options.cachedModels ?? (await listCachedModels(options.daBin, { env }));
	const cachedIds = new Set(cachedModels.map((item) => item.id.toLowerCase()));

	const isLocalAntkFile = (spec) => {
		if (!spec.endsWith(".antk")) return false;
		try {
			return fs.statSync(expandHomePath(spec)).isFile();
		} catch {
			return false;
		}
	};

	const isCachedOrLocal = (spec) => {
		const baseId = spec.split(":")[0].trim().toLowerCase();
		return cachedIds.has(baseId) || isLocalAntkFile(spec);
	};

	const requested = options.requestedModel?.trim();
	if (requested) {
		if (!isValidModelSpec(requested)) return null;
		if (options.allowUncachedExplicit || isCachedOrLocal(requested)) return requested;
		return null;
	}

	const preferredCandidates = [
		env.DESERTANT_PI_MODEL?.trim(),
		env.DESERTANT_MODEL?.trim(),
		typeof serveConfig.model === "string" ? serveConfig.model.trim() : "",
	].filter(Boolean);

	for (const candidate of preferredCandidates) {
		if (isValidModelSpec(candidate) && isCachedOrLocal(candidate)) {
			return candidate;
		}
	}

	return cachedModels[0]?.id ?? null;
}

/**
 * Wait for `ms` milliseconds, resolving early if `signal` aborts.
 * @param {number} ms
 * @param {AbortSignal} [signal]
 */
function sleep(ms, signal) {
	if (signal?.aborted) return Promise.resolve();
	return new Promise((resolve) => {
		const timer = setTimeout(() => {
			signal?.removeEventListener("abort", onAbort);
			resolve();
		}, ms);
		timer.unref?.();
		const onAbort = () => {
			clearTimeout(timer);
			resolve();
		};
		signal?.addEventListener("abort", onAbort, { once: true });
	});
}

/**
 * Return true when a live registry record owns the given TCP port.
 * @param {{ port?: number, directURL?: string, url?: string }} record
 * @param {number} port
 * @returns {boolean}
 */
function recordOwnsPort(record, port) {
	if (record.port === port) return true;
	for (const rawUrl of [record.directURL, record.url]) {
		if (!rawUrl) continue;
		try {
			const parsed = new URL(rawUrl);
			const urlPort = parsed.port ? Number(parsed.port) : parsed.protocol === "https:" ? 443 : 80;
			if (urlPort === port) return true;
		} catch {
			// Ignore malformed URLs.
		}
	}
	return false;
}

/**
 * Build the validated CLI argument array for `da serve`.
 * Omit `--port` when no explicit port is provided so `da serve` handles port fallback natively.
 * @param {{ model: string, port?: number | null, env?: NodeJS.ProcessEnv, serveConfig?: Record<string, unknown> }} options
 * @returns {string[]}
 */
export function buildServeArgs({ model, port, env = process.env, serveConfig = {} }) {
	if (!isValidModelSpec(model)) {
		throw new Error(`Invalid Desert Ant model specifier: ${model}`);
	}

	const args = ["serve", model.trim(), "--host", "127.0.0.1"];
	if (port !== undefined && port !== null && port !== "") {
		const validPort = parsePort(port);
		if (!validPort) {
			throw new Error(`Invalid port number: ${port}`);
		}
		args.push("--port", String(validPort));
	}
	args.push("--no-open", "--no-ui", "--quiet");

	const rawContext =
		env.DESERTANT_PI_CONTEXT?.trim() ||
		env.DESERTANT_CONTEXT?.trim() ||
		(serveConfig.context !== undefined ? String(serveConfig.context).trim() : "");
	if (rawContext && isValidContextValue(rawContext)) {
		args.push("--context", rawContext);
	}

	const rawEdition = (
		env.DESERTANT_PI_EDITION?.trim() ||
		env.DESERTANT_EDITION?.trim() ||
		(typeof serveConfig.edition === "string" ? serveConfig.edition.trim() : "")
	).toLowerCase();
	if (rawEdition && isValidEditionValue(rawEdition)) {
		args.push("--edition", rawEdition);
	}

	return args;
}

/**
 * Stop a child process started by this extension cleanly, escalating to SIGKILL after a grace period.
 * @param {import("node:child_process").ChildProcess} child
 * @param {() => void} cleanupExitHook
 */
function createStopHandle(child, cleanupExitHook) {
	let stopPromise = null;
	return async function stopManagedChild() {
		if (stopPromise) return stopPromise;
		stopPromise = (async () => {
			cleanupExitHook();
			if (!child || child.exitCode !== null || child.signalCode !== null) return;
			const pid = child.pid;
			if (!pid || !isProcessAlive(pid)) return;

			const exitPromise = new Promise((resolve) => {
				child.once("exit", resolve);
			});

			try {
				child.kill("SIGTERM");
			} catch {
				return;
			}

			await Promise.race([exitPromise, sleep(SHUTDOWN_GRACE_MS)]);
			if (child.exitCode === null && child.signalCode === null && isProcessAlive(pid)) {
				try {
					child.kill("SIGKILL");
				} catch {
					// Already exited.
				}
				await Promise.race([exitPromise, sleep(500)]);
			}
		})();
		return stopPromise;
	};
}

/**
 * Auto-start a managed `da serve` process, wait until `/health` and `/v1/models` are ready
 * (reading the bound port from `~/.cache/desert-ant/servers/<pid>.json`), and return a handle
 * that stops ONLY the spawned child when Pi shuts down.
 *
 * @param {{ model?: string, env?: NodeJS.ProcessEnv, registryDir?: string, timeoutMs?: number, signal?: AbortSignal, fetchImpl?: typeof fetch, spawnFn?: typeof spawn, daBin?: string, allowUncachedExplicit?: boolean }} [options]
 */
export async function startManagedServer(options = {}) {
	const env = options.env ?? process.env;
	const registryDir = options.registryDir ?? getServerRegistryDir(env);
	const signal = options.signal;
	const fetchImpl = options.fetchImpl ?? globalThis.fetch;
	const spawnFn = options.spawnFn ?? spawn;

	// Never clobber or duplicate a server that came up right before we started.
	const existing = await discoverRunningServer({ env, registryDir, signal, fetchImpl });
	if (existing && !existing.unreachable) {
		return {
			server: existing,
			managed: false,
			pid: existing.pid,
			stop: async () => {},
		};
	}

	const daBin = options.daBin ?? findDaBinary(env);
	if (!daBin) {
		throw new Error("Could not find the da or desertant binary on PATH.");
	}

	const serveConfig = readServeConfig(env);
	const requestedModel = options.model?.trim();
	if (requestedModel && !isValidModelSpec(requestedModel)) {
		throw new Error(`Invalid Desert Ant model specifier: ${requestedModel}`);
	}
	const model = await resolveAutoStartModel({
		daBin,
		requestedModel,
		env,
		serveConfig,
		allowUncachedExplicit: options.allowUncachedExplicit === true,
	});
	if (!model) {
		if (requestedModel) {
			throw new Error(`Model '${requestedModel}' is not cached. Run \`da pull ${requestedModel}\` first.`);
		}
		throw new Error("No cached Desert Ant language models found. Run `da pull <model>` first.");
	}

	const explicitPort = parsePort(env.DESERTANT_PI_PORT) ?? parsePort(env.DESERTANT_PORT);
	const fallbackProbePort = explicitPort ?? parsePort(serveConfig.port) ?? DEFAULT_PORT;
	const args = buildServeArgs({ model, port: explicitPort, env, serveConfig });

	const childEnv = {
		...env,
		DESERTANT_NO_OPEN: "1",
	};

	const child = spawnFn(daBin, args, {
		stdio: ["ignore", "ignore", "pipe"],
		env: childEnv,
		detached: false,
		shell: false,
		windowsHide: true,
	});

	let stderrTail = "";
	child.stderr?.on("data", (chunk) => {
		stderrTail = (stderrTail + chunk.toString("utf8")).slice(-MAX_STDERR_BYTES);
	});

	let exited = false;
	let exitStatus = "";

	const terminateChildSync = () => {
		if (!exited && child.pid && isProcessAlive(child.pid)) {
			try {
				child.kill("SIGTERM");
			} catch {
				// Process already gone.
			}
		}
	};
	const onSignal = (sig) => {
		cleanupExitHook();
		terminateChildSync();
		// Preserve default termination when no other handler owns this signal.
		if (process.listenerCount(sig) === 0) {
			try {
				process.kill(process.pid, sig);
			} catch {
				process.exit(sig === "SIGHUP" ? 129 : 143);
			}
		}
	};
	const onSigTerm = () => onSignal("SIGTERM");
	const onSigHup = () => onSignal("SIGHUP");

	process.once("exit", terminateChildSync);
	process.once("SIGTERM", onSigTerm);
	process.once("SIGHUP", onSigHup);
	const cleanupExitHook = () => {
		process.removeListener("exit", terminateChildSync);
		process.removeListener("SIGTERM", onSigTerm);
		process.removeListener("SIGHUP", onSigHup);
	};

	child.once("exit", (code, sig) => {
		exited = true;
		exitStatus = sig ? `signal ${sig}` : `exit code ${code}`;
		cleanupExitHook();
	});
	child.once("error", (error) => {
		exited = true;
		exitStatus = error.message;
		cleanupExitHook();
	});

	const stop = createStopHandle(child, cleanupExitHook);
	const envTimeout = Number(env.DESERTANT_PI_START_TIMEOUT_MS);
	const timeoutMs =
		options.timeoutMs ??
		(Number.isFinite(envTimeout) && envTimeout >= 1000 ? envTimeout : DEFAULT_START_TIMEOUT_MS);
	const deadline = Date.now() + timeoutMs;

	try {
		while (Date.now() < deadline) {
			if (signal?.aborted) {
				throw new Error("Canceled while waiting for da serve to start.");
			}
			if (exited) {
				// If a concurrent `da serve` won the port while we were starting, attach to it cleanly.
				const raced = await discoverRunningServer({ env, registryDir, signal, fetchImpl });
				if (raced && !raced.unreachable) {
					cleanupExitHook();
					return {
						server: raced,
						managed: false,
						pid: raced.pid,
						stop: async () => {},
					};
				}
				const detail = stderrTail.trim();
				throw new Error(
					`da serve exited before becoming ready (${exitStatus})${detail ? `: ${detail}` : ""}`,
				);
			}

			const record = child.pid ? readServerRecordForPid(registryDir, child.pid) : null;
			let candidateUrl = null;
			let displayUrl = null;
			if (record) {
				const preferred = [record.directURL, record.url].find((u) => u && isAllowedAutoProbeUrl(u));
				if (preferred) {
					candidateUrl = preferred;
					displayUrl = record.url || preferred;
				}
			} else {
				const liveRecords = readServerRecords(registryDir);
				const portOwnedByOther = liveRecords.some(
					(other) => other.pid !== child.pid && recordOwnsPort(other, fallbackProbePort),
				);
				if (!portOwnedByOther) {
					candidateUrl = `http://127.0.0.1:${fallbackProbePort}`;
					displayUrl = candidateUrl;
				}
			}

			if (candidateUrl) {
				const inspected = await inspectServer(candidateUrl, {
					displayUrl: displayUrl || candidateUrl,
					pid: child.pid ?? null,
					source: "managed",
					requireHeader: true,
					timeoutMs: 1000,
					signal,
					fetchImpl,
				});

				if (inspected && inspected.piModels.length > 0) {
					return {
						server: inspected,
						managed: true,
						pid: child.pid ?? null,
						stop,
					};
				}
			}

			await sleep(POLL_INTERVAL_MS, signal);
		}

		throw new Error(`Timed out after ${Math.round(timeoutMs / 1000)}s waiting for da serve to become ready.`);
	} catch (error) {
		await stop();
		throw error;
	}
}
