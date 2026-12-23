import {
	DEFAULT_PORT,
	PROVIDER_ID,
	PROVIDER_NAME,
	discoverRunningServer,
	getAgentDir,
	getServerRegistryDir,
	hasModelsJsonProvider,
} from "./discovery.js";
import { isValidModelSpec, shouldAutoStart, startManagedServer } from "./server.js";

/**
 * Create a testable controller managing Desert Ant provider registration and optional managed `da serve` lifecycle.
 *
 * @param {import("@earendil-works/pi-coding-agent").ExtensionAPI} pi
 * @param {{ env?: NodeJS.ProcessEnv, argv?: string[], agentDir?: string, registryDir?: string, fetchImpl?: typeof fetch, discoverFn?: typeof discoverRunningServer, startFn?: typeof startManagedServer }} [deps]
 */
export function createDesertAntController(pi, deps = {}) {
	const env = deps.env ?? process.env;
	const argv = deps.argv ?? process.argv;
	const agentDir = deps.agentDir ?? getAgentDir(env, undefined, argv);
	const registryDir = deps.registryDir ?? getServerRegistryDir(env);
	const fetchImpl = deps.fetchImpl ?? globalThis.fetch;
	const discoverFn = deps.discoverFn ?? discoverRunningServer;
	const startFn = deps.startFn ?? startManagedServer;

	/** @type {{ server: any, managed: boolean, pid: number | null, stop: () => Promise<void> } | null} */
	let managedHandle = null;
	/** @type {any} */
	let activeServer = null;
	/** @type {Promise<any> | null} */
	let startInFlight = null;

	/**
	 * Refresh the live model catalog from any running `da serve` (tracks port changes and model swaps).
	 * Returns undefined when offline and `models.json` already defines `desert-ant` so Pi preserves
	 * static models written by `da serve --configure-pi`.
	 * @param {{ signal?: AbortSignal, allowNetwork?: boolean }} [context]
	 */
	async function refreshModels(context = {}) {
		const discovered = await discoverFn({
			env,
			registryDir,
			signal: context?.signal,
			fetchImpl,
			allowNetwork: context?.allowNetwork,
		});
		if (discovered && !discovered.unreachable) {
			const previousUrl = activeServer?.url ?? null;
			activeServer = discovered;
			if (discovered.url !== previousUrl) {
				registerForServer(discovered);
			}
			return discovered.piModels;
		}
		activeServer = null;
		if (hasModelsJsonProvider(agentDir, PROVIDER_ID)) {
			return undefined;
		}
		return [];
	}

	/**
	 * Register the `desert-ant` provider cleanly with Pi without conflicting with `~/.pi/agent/models.json`.
	 * @param {any | null} server
	 */
	function registerForServer(server) {
		if (server && !server.unreachable) {
			activeServer = server;
			pi.registerProvider(PROVIDER_ID, {
				name: PROVIDER_NAME,
				baseUrl: `${server.url}/v1`,
				apiKey: "local",
				api: "openai-completions",
				models: server.piModels,
				refreshModels,
			});
			return;
		}

		activeServer = null;
		// When `da serve --configure-pi` already wrote `desert-ant` into `~/.pi/agent/models.json`,
		// keep its static baseUrl and models intact until a live server is discovered.
		if (hasModelsJsonProvider(agentDir, PROVIDER_ID)) {
			pi.registerProvider(PROVIDER_ID, {
				name: PROVIDER_NAME,
				refreshModels,
			});
			return;
		}

		pi.registerProvider(PROVIDER_ID, {
			name: PROVIDER_NAME,
			baseUrl: `http://127.0.0.1:${DEFAULT_PORT}/v1`,
			apiKey: "local",
			api: "openai-completions",
			models: [],
			refreshModels,
		});
	}

	/**
	 * Ensure a single-flight managed `da serve` startup when no server is running.
	 * @param {{ model?: string, signal?: AbortSignal, allowUncachedExplicit?: boolean }} [options]
	 */
	async function ensureStarted(options = {}) {
		if (startInFlight) return startInFlight;
		startInFlight = (async () => {
			const handle = await startFn({
				model: options.model,
				env,
				registryDir,
				signal: options.signal,
				fetchImpl,
				allowUncachedExplicit: options.allowUncachedExplicit,
			});
			if (handle.managed) {
				managedHandle = handle;
			}
			registerForServer(handle.server);
			return handle;
		})();
		try {
			return await startInFlight;
		} finally {
			startInFlight = null;
		}
	}

	/**
	 * Discover an existing server on startup, or auto-start `da serve` cleanly if enabled and a cached model exists.
	 */
	async function initialize() {
		const existing = await discoverFn({ env, registryDir, fetchImpl });
		if (existing && !existing.unreachable) {
			registerForServer(existing);
			return;
		}

		if (!existing?.explicit && shouldAutoStart({ env, argv })) {
			try {
				await ensureStarted();
				return;
			} catch {
				// No binary or cached model yet; fall through to clean registration without failing Pi startup.
			}
		}

		registerForServer(null);
	}

	/**
	 * Stop the managed `da serve` child if this extension spawned it. Never stops an externally started server.
	 */
	async function shutdown() {
		const handle = managedHandle;
		managedHandle = null;
		if (handle) {
			await handle.stop();
		}
	}

	function getState() {
		return {
			activeServer,
			managed: Boolean(managedHandle),
			managedPid: managedHandle?.pid ?? null,
		};
	}

	return {
		initialize,
		refreshModels,
		registerForServer,
		ensureStarted,
		shutdown,
		getState,
	};
}

/**
 * Pi extension entrypoint for Desert Ant Labs local LLM serving (`da serve`).
 * @param {import("@earendil-works/pi-coding-agent").ExtensionAPI} pi
 * @param {{ env?: NodeJS.ProcessEnv, argv?: string[], agentDir?: string, registryDir?: string, fetchImpl?: typeof fetch, discoverFn?: typeof discoverRunningServer, startFn?: typeof startManagedServer }} [deps]
 */
export default async function desertAntExtension(pi, deps = {}) {
	const env = deps.env ?? process.env;
	const registryDir = deps.registryDir ?? getServerRegistryDir(env);
	const fetchImpl = deps.fetchImpl ?? globalThis.fetch;
	const discoverFn = deps.discoverFn ?? discoverRunningServer;
	const controller = createDesertAntController(pi, deps);
	await controller.initialize();

	pi.on("session_shutdown", async () => {
		await controller.shutdown();
	});

	pi.registerCommand("desert-ant", {
		description: "Inspect, refresh, start, or stop the local Desert Ant server (da serve)",
		handler: async (args, ctx) => {
			const parts = String(args ?? "")
				.trim()
				.split(/\s+/)
				.filter(Boolean);
			const subcommand = (parts[0] || "status").toLowerCase();

			if (subcommand === "status") {
				const live = await discoverFn({ env, registryDir, fetchImpl });
				const state = controller.getState();
				if (!live || live.unreachable) {
					ctx.ui.notify("No running da serve instance found. Run /desert-ant start or `da serve <model>`.", "warning");
					return;
				}
				const mode = state.managed && state.managedPid === live.pid ? "managed by Pi" : "external";
				const ctxTokens = live.health?.context_window ? `${live.health.context_window} ctx` : "unknown ctx";
				ctx.ui.notify(
					`Desert Ant: ${live.health?.model || "ready"} at ${live.displayUrl} (${ctxTokens}, ${live.piModels.length} models, ${mode})`,
					"info",
				);
				return;
			}

			if (subcommand === "refresh") {
				const live = await discoverFn({ env, registryDir, fetchImpl });
				controller.registerForServer(live);
				await ctx.modelRegistry.refresh({ providers: [PROVIDER_ID], allowNetwork: true });
				if (live && !live.unreachable) {
					ctx.ui.notify(`Refreshed Desert Ant (${live.piModels.length} models at ${live.displayUrl}).`, "info");
				} else {
					ctx.ui.notify("No running da serve instance found during refresh.", "warning");
				}
				return;
			}

			if (subcommand === "start") {
				const requestedModel = parts[1];
				if (requestedModel && !isValidModelSpec(requestedModel)) {
					ctx.ui.notify(`Invalid model specifier: ${requestedModel}`, "error");
					return;
				}
				try {
					const handle = await controller.ensureStarted({ model: requestedModel });
					await ctx.modelRegistry.refresh({ providers: [PROVIDER_ID], allowNetwork: true });
					const runningModel =
						typeof handle.server.health?.model === "string" ? handle.server.health.model.trim() : "";
					if (!handle.managed && requestedModel && runningModel) {
						const requestedBase = requestedModel.split(":")[0].trim().toLowerCase();
						const runningBase = runningModel.split(":")[0].trim().toLowerCase();
						if (requestedBase && runningBase && requestedBase !== runningBase) {
							ctx.ui.notify(
								`da serve is already running at ${handle.server.displayUrl} with ${runningModel} instead of ${requestedModel}. Select ${requestedModel} in Pi or stop the running server first.`,
								"warning",
							);
							return;
						}
					}
					const label = handle.managed ? "Started" : "Connected to existing";
					ctx.ui.notify(
						`${label} da serve (${runningModel || "ready"}) at ${handle.server.displayUrl}.`,
						"info",
					);
				} catch (error) {
					ctx.ui.notify(error instanceof Error ? error.message : String(error), "error");
				}
				return;
			}

			if (subcommand === "stop") {
				const state = controller.getState();
				if (!state.managed) {
					ctx.ui.notify("Pi did not start the active da serve process, so it was left running.", "warning");
					return;
				}
				await controller.shutdown();
				const remaining = await discoverFn({ env, registryDir, fetchImpl });
				controller.registerForServer(remaining);
				await ctx.modelRegistry.refresh({ providers: [PROVIDER_ID], allowNetwork: true });
				ctx.ui.notify("Stopped the Pi-managed da serve process.", "info");
				return;
			}

			ctx.ui.notify("Usage: /desert-ant [status|refresh|start [model]|stop]", "info");
		},
	});
}
