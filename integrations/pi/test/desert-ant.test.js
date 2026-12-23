import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import * as fs from "node:fs";
import * as http from "node:http";
import * as os from "node:os";
import * as path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
	DEFAULT_PORT,
	FALLBACK_PORTS,
	PROVIDER_ID,
	discoverRunningServer,
	fetchModels,
	hasModelsJsonProvider,
	isAllowedAutoProbeUrl,
	isLoopbackUrl,
	isProcessAlive,
	normalizeBaseUrl,
	probeHealth,
	readServerRecordForPid,
	readServerRecords,
	toPiModels,
} from "../extensions/desert-ant/discovery.js";
import desertAntExtension, { createDesertAntController } from "../extensions/desert-ant/index.js";
import {
	buildServeArgs,
	findDaBinary,
	isValidContextValue,
	isValidModelSpec,
	resolveAutoStartModel,
	shouldAutoStart,
	startManagedServer,
} from "../extensions/desert-ant/server.js";

const PACKAGE_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

function makeTempDir(prefix = "pi-desertant-test-") {
	return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function startMockHttpServer(handler) {
	return new Promise((resolve, reject) => {
		const server = http.createServer(handler);
		server.once("error", reject);
		server.listen(0, "127.0.0.1", () => {
			const addr = server.address();
			resolve({
				server,
				port: addr.port,
				url: `http://127.0.0.1:${addr.port}`,
				close: () => new Promise((done) => server.close(() => done())),
			});
		});
	});
}

test("package.json manifest and package files meet Pi package requirements", () => {
	const pkgPath = path.join(PACKAGE_ROOT, "package.json");
	const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8"));

	assert.equal(pkg.name, "@desert-ant-labs/pi-desertant");
	assert.equal(pkg.type, "module");
	assert.equal(pkg.license, "SEE LICENSE IN LICENSE.md");
	assert.deepEqual(pkg.engines, { node: ">=20.3.0" });
	assert.ok(Array.isArray(pkg.files) && pkg.files.includes("LICENSE.md"));
	assert.ok(Array.isArray(pkg.keywords) && pkg.keywords.includes("pi-package"));
	assert.deepEqual(pkg.pi, { extensions: ["./extensions"], skills: ["./skills"] });
	assert.equal(pkg.dependencies, undefined, "Host-provided Pi packages must not be listed in dependencies");

	assert.ok(fs.existsSync(path.join(PACKAGE_ROOT, "LICENSE.md")));
	assert.ok(fs.existsSync(path.join(PACKAGE_ROOT, "extensions/desert-ant/index.js")));
	assert.ok(fs.existsSync(path.join(PACKAGE_ROOT, "skills/desertant/SKILL.md")));

	// Enforce Desert Ant Labs zero em/en dash rule across the package, and zero exclamation marks in docs.
	const filesToScan = [
		pkgPath,
		path.join(PACKAGE_ROOT, "README.md"),
		path.join(PACKAGE_ROOT, "LICENSE.md"),
		path.join(PACKAGE_ROOT, "skills/desertant/SKILL.md"),
		path.join(PACKAGE_ROOT, "extensions/desert-ant/index.js"),
		path.join(PACKAGE_ROOT, "extensions/desert-ant/discovery.js"),
		path.join(PACKAGE_ROOT, "extensions/desert-ant/server.js"),
	];
	for (const filePath of filesToScan) {
		const content = fs.readFileSync(filePath, "utf8");
		assert.doesNotMatch(content, /[\u2013\u2014]/, `Found em/en dash in ${filePath}`);
	}
	for (const docPath of [
		path.join(PACKAGE_ROOT, "README.md"),
		path.join(PACKAGE_ROOT, "skills/desertant/SKILL.md"),
	]) {
		const content = fs.readFileSync(docPath, "utf8");
		assert.doesNotMatch(content, /!/, `Found exclamation mark in ${docPath}`);
	}
});

test("normalizeBaseUrl validates schemes, strips /v1, and rejects unsafe inputs", () => {
	assert.equal(normalizeBaseUrl("http://127.0.0.1:11437/v1/"), "http://127.0.0.1:11437");
	assert.equal(normalizeBaseUrl("127.0.0.1:8080"), "http://127.0.0.1:8080");
	assert.equal(normalizeBaseUrl("https://host.ts.net/v1"), "https://host.ts.net");
	assert.equal(normalizeBaseUrl("file:///etc/passwd"), null);
	assert.equal(normalizeBaseUrl("javascript:alert(1)"), null);
	assert.equal(normalizeBaseUrl("http://user:pass@127.0.0.1:11437"), null);
	assert.equal(normalizeBaseUrl("http://127.0.0.1:11437\r\nX-Injected: 1"), null);
});

test("isProcessAlive handles alive, EPERM, ESRCH, and invalid PIDs", () => {
	assert.equal(isProcessAlive(process.pid), true);
	assert.equal(isProcessAlive(-1), false);
	assert.equal(isProcessAlive(0), false);
	assert.equal(isProcessAlive("123"), false);
	assert.equal(
		isProcessAlive(42, () => {
			const err = new Error("not permitted");
			err.code = "EPERM";
			throw err;
		}),
		true,
	);
	assert.equal(
		isProcessAlive(42, () => {
			const err = new Error("no such process");
			err.code = "ESRCH";
			throw err;
		}),
		false,
	);
});

test("readServerRecords filters dead PIDs and malformed files and sorts newest first", () => {
	const dir = makeTempDir();
	try {
		fs.writeFileSync(path.join(dir, "broken.json"), "{not-json");
		fs.writeFileSync(
			path.join(dir, "1001.json"),
			JSON.stringify({
				pid: 1001,
				url: "http://127.0.0.1:11437",
				directURL: "http://127.0.0.1:11437",
				startedAt: "2026-12-23T07:00:00Z",
			}),
		);
		fs.writeFileSync(
			path.join(dir, "1002.json"),
			JSON.stringify({
				pid: 1002,
				url: "http://127.0.0.1:11438",
				directURL: "http://127.0.0.1:11438",
				startedAt: "2026-12-23T07:05:00Z",
			}),
		);
		fs.writeFileSync(
			path.join(dir, "9999.json"),
			JSON.stringify({
				pid: 9999,
				url: "http://127.0.0.1:8080",
				directURL: "http://127.0.0.1:8080",
				startedAt: "2026-12-23T08:00:00Z",
			}),
		);

		const alive = new Set([1001, 1002]);
		const records = readServerRecords(dir, {
			killFn: (pid) => {
				if (!alive.has(pid)) {
					const err = new Error("ESRCH");
					err.code = "ESRCH";
					throw err;
				}
			},
		});

		assert.deepEqual(
			records.map((r) => r.pid),
			[1002, 1001],
		);
	} finally {
		fs.rmSync(dir, { recursive: true, force: true });
	}
});

test("discoverRunningServer prefers alive registry record, requires X-Desert-Ant-Server header, and checks fallback ports", async () => {
	const registryDir = makeTempDir();
	const nonDaServer = await startMockHttpServer((req, res) => {
		res.writeHead(200, { "Content-Type": "application/json" });
		res.end(JSON.stringify({ status: "ok", model: "impostor" }));
	});
	const daServer = await startMockHttpServer((req, res) => {
		res.setHeader("X-Desert-Ant-Server", "1");
		res.setHeader("Content-Type", "application/json");
		if (req.url === "/health") {
			res.end(
				JSON.stringify({
					status: "ok",
					model: "diffusion-gemma-26b",
					edition: "Desert Ant Silver",
					context_window: 32768,
				}),
			);
			return;
		}
		if (req.url === "/v1/models") {
			res.end(
				JSON.stringify({
					object: "list",
					data: [
						{
							id: "diffusion-gemma-26b",
							display_name: "DiffusionGemma 26B",
							context_window: 32768,
							max_model_len: 32768,
							max_tokens: 32752,
						},
						{
							id: "qwen3.5-4b",
							display_name: "Qwen3.5 4B",
							max_model_len: 131072,
						},
					],
				}),
			);
			return;
		}
		res.writeHead(404);
		res.end("{}");
	});

	try {
		assert.deepEqual(FALLBACK_PORTS, [11437, 8080]);
		assert.equal(DEFAULT_PORT, 11437);

		// Fallback probe must ignore an unrelated HTTP server missing X-Desert-Ant-Server: 1.
		const viaFallback = await discoverRunningServer({
			env: {},
			registryDir,
			fallbackPorts: [nonDaServer.port, daServer.port],
		});
		assert.ok(viaFallback);
		assert.equal(viaFallback.source, "fallback");
		assert.equal(viaFallback.url, daServer.url);
		assert.equal(viaFallback.piModels.length, 2);
		assert.equal(viaFallback.piModels[0].contextWindow, 32768);
		assert.equal(viaFallback.piModels[0].maxTokens, 32752);
		assert.equal(viaFallback.piModels[1].contextWindow, 131072);

		// Registry entry with alive PID is discovered directly.
		fs.writeFileSync(
			path.join(registryDir, `${process.pid}.json`),
			JSON.stringify({
				pid: process.pid,
				url: daServer.url,
				directURL: daServer.url,
				port: daServer.port,
				model: "diffusion-gemma-26b",
				startedAt: new Date().toISOString(),
			}),
		);
		const viaRegistry = await discoverRunningServer({
			env: {},
			registryDir,
			fallbackPorts: [],
		});
		assert.ok(viaRegistry);
		assert.equal(viaRegistry.source, "registry");
		assert.equal(viaRegistry.pid, process.pid);
		assert.equal(viaRegistry.url, daServer.url);
	} finally {
		await nonDaServer.close();
		await daServer.close();
		fs.rmSync(registryDir, { recursive: true, force: true });
	}
});

test("toPiModels reads context_window, max_model_len, meta.n_ctx, and falls back cleanly", () => {
	const models = toPiModels(
		[
			{ id: "m1", display_name: "Model One", context_window: 65536 },
			{ id: "m2", max_model_len: 131072 },
			{ id: "m3", meta: { n_ctx: 16384 } },
			{ id: "m4" },
			{ id: "m1", context_window: 999 }, // duplicate ignored
		],
		{ context_window: 32768 },
		"http://127.0.0.1:11437",
	);

	assert.equal(models.length, 4);
	assert.equal(models[0].contextWindow, 65536);
	assert.equal(models[0].maxTokens, 65520);
	assert.equal(models[0].baseUrl, "http://127.0.0.1:11437/v1");
	assert.equal(models[1].contextWindow, 131072);
	assert.equal(models[2].contextWindow, 16384);
	assert.equal(models[3].contextWindow, 32768);
});

test("CLI argument validation blocks flag injection and invalid options", () => {
	assert.equal(isValidModelSpec("diffusion-gemma-26b"), true);
	assert.equal(isValidModelSpec("qwen4-35b-a3b:standard"), true);
	assert.equal(isValidModelSpec("--host"), false);
	assert.equal(isValidModelSpec("-p"), false);
	assert.equal(isValidModelSpec("model\n--public"), false);
	assert.equal(isValidModelSpec("model\0"), false);

	assert.equal(isValidContextValue("32k"), true);
	assert.equal(isValidContextValue("128K"), true);
	assert.equal(isValidContextValue("auto"), true);
	assert.equal(isValidContextValue("max"), true);
	assert.equal(isValidContextValue("32k; rm -rf /"), false);

	const defaultPortArgs = buildServeArgs({ model: "diffusion-gemma-26b" });
	assert.deepEqual(defaultPortArgs, [
		"serve",
		"diffusion-gemma-26b",
		"--host",
		"127.0.0.1",
		"--no-open",
		"--no-ui",
		"--quiet",
	]);

	assert.throws(() => buildServeArgs({ model: "--public", port: 11437 }), /Invalid Desert Ant model/);
	assert.throws(() => buildServeArgs({ model: "diffusion-gemma-26b", port: 99999 }), /Invalid port number/);
	const args = buildServeArgs({
		model: "diffusion-gemma-26b",
		port: 11437,
		env: { DESERTANT_CONTEXT: "64k", DESERTANT_EDITION: "silver" },
	});
	assert.deepEqual(args, [
		"serve",
		"diffusion-gemma-26b",
		"--host",
		"127.0.0.1",
		"--port",
		"11437",
		"--no-open",
		"--no-ui",
		"--quiet",
		"--context",
		"64k",
		"--edition",
		"silver",
	]);
});

test("shouldAutoStart and resolveAutoStartModel respect env flags, CLI provider, and cache", async () => {
	assert.equal(shouldAutoStart({ env: { DESERTANT_AUTOSTART: "0" }, argv: ["node", "pi"] }), false);
	assert.equal(shouldAutoStart({ env: { DESERTANT_PI_AUTOSTART: "false" }, argv: ["node", "pi"] }), false);
	assert.equal(shouldAutoStart({ env: {}, argv: ["node", "pi", "--provider", "anthropic"] }), false);
	assert.equal(shouldAutoStart({ env: {}, argv: ["node", "pi", "--model", "anthropic/claude-sonnet"] }), false);
	assert.equal(shouldAutoStart({ env: {}, argv: ["node", "pi", "--provider", "desert-ant"] }), true);
	assert.equal(shouldAutoStart({ env: {}, argv: ["node", "pi"] }), true);

	// Never selects an uncached model automatically; falls back to a cached one.
	const picked = await resolveAutoStartModel({
		daBin: "/bin/echo",
		env: { DESERTANT_MODEL: "not-downloaded-yet" },
		serveConfig: {},
		cachedModels: [{ id: "diffusion-gemma-26b", name: "DiffusionGemma 26B" }],
	});
	assert.equal(picked, "diffusion-gemma-26b");

	// Returns null when nothing is cached locally.
	const none = await resolveAutoStartModel({
		daBin: "/bin/echo",
		env: {},
		serveConfig: {},
		cachedModels: [],
	});
	assert.equal(none, null);
});

test("controller coexists cleanly with ~/.pi/agent/models.json and tracks port drift on refresh", async () => {
	const agentDir = makeTempDir("pi-agent-");
	const registryDir = makeTempDir("pi-reg-");
	try {
		// Simulate `da serve --configure-pi` having written `~/.pi/agent/models.json`.
		fs.writeFileSync(
			path.join(agentDir, "models.json"),
			JSON.stringify({
				providers: {
					"desert-ant": {
						baseUrl: "http://127.0.0.1:8080/v1",
						apiKey: "local",
						api: "openai-completions",
						models: [{ id: "qwen4-35b-a3b", name: "Qwen4 35B-A3B (local)", contextWindow: 32768, maxTokens: 32752 }],
					},
				},
			}),
		);
		assert.equal(hasModelsJsonProvider(agentDir), true);

		const registrations = [];
		const fakePi = {
			registerProvider(name, config) {
				registrations.push({ name, config });
			},
		};

		// Case 1: No live server and autostart disabled -> preserve models.json without clobbering.
		const offlineController = createDesertAntController(fakePi, {
			env: { DESERTANT_AUTOSTART: "0" },
			agentDir,
			registryDir,
			discoverFn: async () => null,
		});
		await offlineController.initialize();
		assert.equal(registrations.length, 1);
		assert.equal(registrations[0].name, PROVIDER_ID);
		assert.equal(registrations[0].config.models, undefined, "Must not wipe models.json models when server is offline");
		assert.equal(registrations[0].config.baseUrl, undefined, "Must not overwrite models.json baseUrl when server is offline");
		assert.equal(typeof registrations[0].config.refreshModels, "function");
		assert.equal(
			await registrations[0].config.refreshModels({}),
			undefined,
			"refreshModels must return undefined when offline so Pi preserves models.json models",
		);

		// Case 2: Live server on a new port supersedes stale models.json port and tracks drift on refreshModels.
		let currentPort = 11437;
		const onlineController = createDesertAntController(fakePi, {
			env: { DESERTANT_AUTOSTART: "0" },
			agentDir,
			registryDir,
			discoverFn: async () => ({
				url: `http://127.0.0.1:${currentPort}`,
				displayUrl: `http://127.0.0.1:${currentPort}`,
				pid: process.pid,
				health: { status: "ok", model: "diffusion-gemma-26b", context_window: 32768 },
				piModels: toPiModels(
					[{ id: "diffusion-gemma-26b", context_window: 32768 }],
					{ context_window: 32768 },
					`http://127.0.0.1:${currentPort}`,
				),
				source: "registry",
			}),
		});
		await onlineController.initialize();
		assert.equal(registrations.length, 2);
		assert.equal(registrations[1].config.baseUrl, "http://127.0.0.1:11437/v1");
		assert.equal(registrations[1].config.models[0].id, "diffusion-gemma-26b");

		// Server restarts on another port -> refreshModels updates per-model baseUrl AND re-registers provider baseUrl.
		currentPort = 11442;
		const refreshed = await registrations[1].config.refreshModels({});
		assert.equal(refreshed[0].baseUrl, "http://127.0.0.1:11442/v1");
		assert.equal(registrations.length, 3);
		assert.equal(registrations[2].config.baseUrl, "http://127.0.0.1:11442/v1");
	} finally {
		fs.rmSync(agentDir, { recursive: true, force: true });
		fs.rmSync(registryDir, { recursive: true, force: true });
	}
});

test("startManagedServer spawns fake da serve, discovers bound port from servers/<pid>.json, and stops cleanly", async () => {
	const tmpDir = makeTempDir("pi-autostart-");
	const registryDir = path.join(tmpDir, "servers");
	fs.mkdirSync(registryDir, { recursive: true });
	const fakeDa = path.join(tmpDir, "da");

	// Executable fake `da` script supporting `models --group llm --json` and `serve ...`.
	const script = `#!/usr/bin/env node
import * as fs from "node:fs";
import * as http from "node:http";
import * as path from "node:path";

const args = process.argv.slice(2);
if (args[0] === "models") {
  console.log(JSON.stringify([{ id: "fake-llm", name: "Fake LLM", localPath: "/tmp/fake.antk", runnableHere: true }]));
  process.exit(0);
}
if (args[0] === "serve") {
  const model = args[1] || "fake-llm";
  const regDir = path.join(process.env.DESERTANT_CACHE, "servers");
  fs.mkdirSync(regDir, { recursive: true });
  const srv = http.createServer((req, res) => {
    res.setHeader("X-Desert-Ant-Server", "1");
    res.setHeader("Content-Type", "application/json");
    if (req.url === "/health") {
      res.end(JSON.stringify({ status: "ok", model, edition: "Desert Ant Silver", context_window: 65536 }));
      return;
    }
    if (req.url === "/v1/models") {
      res.end(JSON.stringify({ object: "list", data: [{ id: model, display_name: "Fake LLM", context_window: 65536 }] }));
      return;
    }
    res.writeHead(404);
    res.end("{}");
  });
  // Bind an ephemeral port to verify discovery reads servers/<pid>.json rather than assuming --port.
  srv.listen(0, "127.0.0.1", () => {
    const port = srv.address().port;
    const regFile = path.join(regDir, process.pid + ".json");
    fs.writeFileSync(regFile, JSON.stringify({
      pid: process.pid,
      url: "http://127.0.0.1:" + port,
      directURL: "http://127.0.0.1:" + port,
      bindHost: "127.0.0.1",
      port,
      model,
      edition: "silver",
      contextWindow: 65536,
      startedAt: new Date().toISOString()
    }));
    const cleanup = () => {
      try { fs.unlinkSync(regFile); } catch {}
      srv.close(() => process.exit(0));
    };
    process.on("SIGTERM", cleanup);
    process.on("SIGINT", cleanup);
  });
}
`;
	fs.writeFileSync(fakeDa, script, { mode: 0o755 });

	let handle = null;
	const beforeExitListeners = process.listenerCount("exit");
	const beforeSigTermListeners = process.listenerCount("SIGTERM");
	const beforeSigHupListeners = process.listenerCount("SIGHUP");
	try {
		handle = await startManagedServer({
			daBin: fakeDa,
			env: { ...process.env, DESERTANT_CACHE: tmpDir },
			registryDir,
			timeoutMs: 10_000,
		});
		assert.equal(handle.managed, true);
		assert.ok(handle.pid > 0);
		assert.equal(isProcessAlive(handle.pid), true);
		assert.equal(handle.server.health.model, "fake-llm");
		assert.equal(handle.server.piModels[0].contextWindow, 65536);

		await handle.stop();
		assert.equal(isProcessAlive(handle.pid), false, "Managed server must stop cleanly with no orphan process");
		assert.equal(fs.existsSync(path.join(registryDir, `${handle.pid}.json`)), false);
		assert.equal(process.listenerCount("exit"), beforeExitListeners);
		assert.equal(process.listenerCount("SIGTERM"), beforeSigTermListeners);
		assert.equal(process.listenerCount("SIGHUP"), beforeSigHupListeners);
	} finally {
		if (handle) await handle.stop();
		fs.rmSync(tmpDir, { recursive: true, force: true });
	}
});

test("startManagedServer omits --port by default and does not latch onto another PID owning the fallback port", async () => {
	const tmpDir = makeTempDir("pi-race-");
	const registryDir = path.join(tmpDir, "servers");
	fs.mkdirSync(registryDir, { recursive: true });
	const argsLogPath = path.join(tmpDir, "spawn-args.json");
	const fakeDa = path.join(tmpDir, "da");

	// Mock server representing another live `da serve` that starts racing on the fallback port.
	const otherServer = await startMockHttpServer((req, res) => {
		res.setHeader("X-Desert-Ant-Server", "1");
		res.setHeader("Content-Type", "application/json");
		if (req.url === "/health") {
			res.end(JSON.stringify({ status: "ok", model: "other-server-model", context_window: 32768 }));
			return;
		}
		if (req.url === "/v1/models") {
			res.end(JSON.stringify({ object: "list", data: [{ id: "other-server-model", context_window: 32768 }] }));
			return;
		}
		res.writeHead(404);
		res.end("{}");
	});

	const script = `#!/usr/bin/env node
import * as fs from "node:fs";
import * as http from "node:http";
import * as path from "node:path";

const args = process.argv.slice(2);
if (args[0] === "models") {
  console.log(JSON.stringify([{ id: "child-model", name: "Child Model", localPath: "/tmp/c.antk", runnableHere: true }]));
  process.exit(0);
}
if (args[0] === "serve") {
  fs.writeFileSync(${JSON.stringify(argsLogPath)}, JSON.stringify(args));
  const regDir = path.join(process.env.DESERTANT_CACHE, "servers");
  fs.mkdirSync(regDir, { recursive: true });
  const srv = http.createServer((req, res) => {
    res.setHeader("X-Desert-Ant-Server", "1");
    res.setHeader("Content-Type", "application/json");
    if (req.url === "/health") {
      res.end(JSON.stringify({ status: "ok", model: "child-model", context_window: 32768 }));
      return;
    }
    if (req.url === "/v1/models") {
      res.end(JSON.stringify({ object: "list", data: [{ id: "child-model", context_window: 32768 }] }));
      return;
    }
    res.writeHead(404);
    res.end("{}");
  });
  setTimeout(() => {
    srv.listen(0, "127.0.0.1", () => {
      const port = srv.address().port;
      const regFile = path.join(regDir, process.pid + ".json");
      fs.writeFileSync(regFile, JSON.stringify({
        pid: process.pid,
        url: "http://127.0.0.1:" + port,
        directURL: "http://127.0.0.1:" + port,
        bindHost: "127.0.0.1",
        port,
        model: "child-model",
        startedAt: new Date().toISOString()
      }));
      const cleanup = () => {
        try { fs.unlinkSync(regFile); } catch {}
        srv.close(() => process.exit(0));
      };
      process.on("SIGTERM", cleanup);
    });
  }, 400);
}
`;
	fs.writeFileSync(fakeDa, script, { mode: 0o755 });

	let handle = null;
	try {
		// Pass a config dir pointing fallbackProbePort to otherServer.port without setting DESERTANT_PI_PORT.
		const fakeHome = path.join(tmpDir, "home");
		const cfgDir = path.join(fakeHome, ".config", "desertant");
		fs.mkdirSync(cfgDir, { recursive: true });
		fs.writeFileSync(path.join(cfgDir, "config.json"), JSON.stringify({ serve: { port: otherServer.port } }));

		handle = await startManagedServer({
			daBin: fakeDa,
			env: { ...process.env, HOME: fakeHome, DESERTANT_CACHE: tmpDir },
			registryDir,
			timeoutMs: 10_000,
			spawnFn: (bin, args, opts) => {
				// Simulate another live da serve claiming fallbackProbePort right as child spawns.
				fs.writeFileSync(
					path.join(registryDir, `${process.pid}.json`),
					JSON.stringify({
						pid: process.pid,
						url: otherServer.url,
						directURL: otherServer.url,
						port: otherServer.port,
						model: "other-server-model",
						startedAt: new Date().toISOString(),
					}),
				);
				return spawn(bin, args, opts);
			},
		});
		const spawnedArgs = JSON.parse(fs.readFileSync(argsLogPath, "utf8"));
		assert.equal(spawnedArgs.includes("--port"), false, "Default port must omit --port so da serve handles fallback");
		assert.equal(handle.managed, true);
		assert.equal(handle.server.health.model, "child-model");
		assert.notEqual(handle.server.url, otherServer.url);
	} finally {
		if (handle) await handle.stop();
		await otherServer.close();
		fs.rmSync(tmpDir, { recursive: true, force: true });
	}
});

test("shouldAutoStart returns false on read-only CLI flags even when autostart env is enabled", () => {
	for (const flag of ["--list-models", "--list-models=desert-ant", "--help", "-h", "--version", "-v"]) {
		assert.equal(
			shouldAutoStart({ env: { DESERTANT_AUTOSTART: "1" }, argv: ["node", "pi", flag] }),
			false,
			`Expected shouldAutoStart to return false for ${flag}`,
		);
	}
});

test("refreshModels clears stale models when server stops and respects allowNetwork: false", async () => {
	const agentDirWithoutModels = makeTempDir("pi-agent-empty-");
	const agentDirWithModels = makeTempDir("pi-agent-models-");
	const registryDir = makeTempDir("pi-reg-refresh-");
	try {
		fs.writeFileSync(
			path.join(agentDirWithModels, "models.json"),
			JSON.stringify({
				providers: {
					"desert-ant": {
						baseUrl: "http://127.0.0.1:8080/v1",
						apiKey: "local",
						api: "openai-completions",
						models: [{ id: "static-model", name: "Static (local)", contextWindow: 32768, maxTokens: 32752 }],
					},
				},
			}),
		);

		let serverOnline = true;
		const seenAllowNetwork = [];
		const makeLive = (port) => ({
			url: `http://127.0.0.1:${port}`,
			displayUrl: `http://127.0.0.1:${port}`,
			pid: process.pid,
			health: { status: "ok", model: "qwen3.5-4b", context_window: 32768 },
			piModels: toPiModels(
				[{ id: "qwen3.5-4b", context_window: 32768 }],
				{ context_window: 32768 },
				`http://127.0.0.1:${port}`,
			),
			source: "registry",
		});

		const fakePi = { registerProvider() {} };

		// Without models.json: stopping server clears activeServer and returns [].
		const ctrlNoStatic = createDesertAntController(fakePi, {
			env: { DESERTANT_AUTOSTART: "0" },
			agentDir: agentDirWithoutModels,
			registryDir,
			discoverFn: async (opts) => {
				seenAllowNetwork.push(opts.allowNetwork);
				return serverOnline ? makeLive(11437) : null;
			},
		});
		await ctrlNoStatic.initialize();
		assert.ok(ctrlNoStatic.getState().activeServer);
		serverOnline = false;
		const cleared = await ctrlNoStatic.refreshModels({ allowNetwork: false });
		assert.deepEqual(cleared, []);
		assert.equal(ctrlNoStatic.getState().activeServer, null);
		assert.equal(seenAllowNetwork.at(-1), false);

		// With models.json: stopping server clears activeServer and returns undefined so static models remain.
		serverOnline = true;
		const ctrlWithStatic = createDesertAntController(fakePi, {
			env: { DESERTANT_AUTOSTART: "0" },
			agentDir: agentDirWithModels,
			registryDir,
			discoverFn: async () => (serverOnline ? makeLive(11437) : null),
		});
		await ctrlWithStatic.initialize();
		assert.ok(ctrlWithStatic.getState().activeServer);
		serverOnline = false;
		const fallbackToStatic = await ctrlWithStatic.refreshModels({});
		assert.equal(fallbackToStatic, undefined);
		assert.equal(ctrlWithStatic.getState().activeServer, null);

		// End-to-end allowNetwork: false skips remote non-loopback probes.
		const fetchedUrls = [];
		const fakeFetch = async (url) => {
			fetchedUrls.push(String(url));
			throw new Error("should not be called for remote URL");
		};
		const remoteResult = await discoverRunningServer({
			env: { DESERTANT_SERVER_URL: "https://remote.example.com:8443" },
			registryDir,
			fallbackPorts: [],
			allowNetwork: false,
			fetchImpl: fakeFetch,
		});
		assert.equal(remoteResult.explicit, true);
		assert.equal(remoteResult.unreachable, true);
		assert.deepEqual(fetchedUrls, []);
	} finally {
		fs.rmSync(agentDirWithoutModels, { recursive: true, force: true });
		fs.rmSync(agentDirWithModels, { recursive: true, force: true });
		fs.rmSync(registryDir, { recursive: true, force: true });
	}
});

test("discovery hardens against symlinks, pid filename mismatch, redirects, and untrusted auto-probe hosts", async () => {
	const dir = makeTempDir("pi-harden-");
	const outsideFile = path.join(dir, "outside.json");
	const registryDir = path.join(dir, "servers");
	fs.mkdirSync(registryDir, { recursive: true });
	try {
		// Symlink and mismatched filename must be skipped by readServerRecords and readServerRecordForPid.
		const validPayload = JSON.stringify({
			pid: process.pid,
			url: "http://127.0.0.1:11437",
			directURL: "http://127.0.0.1:11437",
			startedAt: "2026-12-23T08:00:00Z",
		});
		fs.writeFileSync(outsideFile, validPayload);
		fs.symlinkSync(outsideFile, path.join(registryDir, `${process.pid}.json`));
		fs.writeFileSync(path.join(registryDir, "999999.json"), validPayload);

		assert.deepEqual(readServerRecords(registryDir), []);
		assert.equal(readServerRecordForPid(registryDir, process.pid), null);

		// probeHealth and fetchModels pass redirect: "error".
		const seenRedirects = [];
		const fakeFetch = async (url, init) => {
			seenRedirects.push(init?.redirect);
			return {
				ok: true,
				headers: { get: (k) => (k.toLowerCase() === "x-desert-ant-server" ? "1" : null) },
				json: async () => (String(url).endsWith("/health") ? { status: "ok" } : { data: [] }),
			};
		};
		assert.ok(await probeHealth("http://127.0.0.1:11437", { fetchImpl: fakeFetch }));
		assert.deepEqual(await fetchModels("http://127.0.0.1:11437", { fetchImpl: fakeFetch }), []);
		assert.deepEqual(seenRedirects, ["error", "error"]);

		// Host classification for auto-probing vs explicit URL.
		assert.equal(isLoopbackUrl("http://127.0.0.1:11437"), true);
		assert.equal(isLoopbackUrl("http://[::1]:11437"), true);
		assert.equal(isLoopbackUrl("http://localhost:11437"), true);
		assert.equal(isLoopbackUrl("http://100.64.1.2:11437"), false);

		assert.equal(isAllowedAutoProbeUrl("http://127.0.0.1:11437"), true);
		assert.equal(isAllowedAutoProbeUrl("http://10.0.1.5:11437"), true);
		assert.equal(isAllowedAutoProbeUrl("http://172.16.0.1:11437"), true);
		assert.equal(isAllowedAutoProbeUrl("http://172.32.0.1:11437"), false);
		assert.equal(isAllowedAutoProbeUrl("http://192.168.1.10:11437"), true);
		assert.equal(isAllowedAutoProbeUrl("http://100.64.0.1:11437"), true);
		assert.equal(isAllowedAutoProbeUrl("http://100.127.255.254:11437"), true);
		assert.equal(isAllowedAutoProbeUrl("http://100.128.0.1:11437"), false);
		assert.equal(isAllowedAutoProbeUrl("http://169.254.169.254"), false);
		assert.equal(isAllowedAutoProbeUrl("https://evil.example.com"), false);

		// Registry record with public/metadata URL must never be auto-probed, while explicit DESERTANT_SERVER_URL is allowed.
		fs.unlinkSync(path.join(registryDir, `${process.pid}.json`));
		fs.writeFileSync(
			path.join(registryDir, `${process.pid}.json`),
			JSON.stringify({
				pid: process.pid,
				url: "https://evil.example.com",
				directURL: "http://169.254.169.254",
				startedAt: "2026-12-23T08:01:00Z",
			}),
		);
		const probed = [];
		const spyFetch = async (url) => {
			probed.push(String(url));
			return {
				ok: true,
				headers: { get: () => "1" },
				json: async () => (String(url).endsWith("/health") ? { status: "ok", model: "remote-llm" } : { data: [{ id: "remote-llm" }] }),
			};
		};
		const fromRegistry = await discoverRunningServer({
			env: {},
			registryDir,
			fallbackPorts: [],
			fetchImpl: spyFetch,
		});
		assert.equal(fromRegistry, null);
		assert.deepEqual(probed, []);

		const fromExplicit = await discoverRunningServer({
			env: { DESERTANT_SERVER_URL: "https://remote.example.com" },
			registryDir,
			fallbackPorts: [],
			fetchImpl: spyFetch,
		});
		assert.ok(fromExplicit);
		assert.equal(fromExplicit.source, "env");
		assert.equal(probed[0], "https://remote.example.com/health");
	} finally {
		fs.rmSync(dir, { recursive: true, force: true });
	}
});

test("concurrent ensureStarted calls coalesce into one startup and DESERTANT_SERVER_URL skips auto-start", async () => {
	const agentDir = makeTempDir("pi-agent-coalesce-");
	const registryDir = makeTempDir("pi-reg-coalesce-");
	try {
		const fakePi = { registerProvider() {} };
		let startCalls = 0;
		let resolveStart;
		const ctrl = createDesertAntController(fakePi, {
			env: { DESERTANT_AUTOSTART: "0" },
			agentDir,
			registryDir,
			discoverFn: async () => null,
			startFn: async () => {
				startCalls++;
				return await new Promise((resolve) => {
					resolveStart = resolve;
				});
			},
		});

		const p1 = ctrl.ensureStarted({ model: "qwen3.5-4b" });
		const p2 = ctrl.ensureStarted({ model: "qwen3.5-4b" });
		assert.equal(startCalls, 1);

		const fakeHandle = {
			managed: true,
			pid: 4242,
			server: {
				url: "http://127.0.0.1:11437",
				displayUrl: "http://127.0.0.1:11437",
				pid: 4242,
				health: { status: "ok", model: "qwen3.5-4b", context_window: 32768 },
				piModels: [],
				source: "managed",
			},
			stop: async () => {},
		};
		resolveStart(fakeHandle);
		const [r1, r2] = await Promise.all([p1, p2]);
		assert.equal(r1, fakeHandle);
		assert.equal(r2, fakeHandle);

		// When DESERTANT_SERVER_URL is set and unreachable, initialize() must skip auto-start.
		let autoStartCalled = false;
		const envCtrl = createDesertAntController(fakePi, {
			env: { DESERTANT_SERVER_URL: "http://127.0.0.1:19999" },
			argv: ["node", "pi"],
			agentDir,
			registryDir,
			discoverFn: async () => ({ explicit: true, url: "http://127.0.0.1:19999", unreachable: true }),
			startFn: async () => {
				autoStartCalled = true;
				throw new Error("should not auto-start when DESERTANT_SERVER_URL is explicitly set");
			},
		});
		await envCtrl.initialize();
		assert.equal(autoStartCalled, false);
	} finally {
		fs.rmSync(agentDir, { recursive: true, force: true });
		fs.rmSync(registryDir, { recursive: true, force: true });
	}
});

test("findDaBinary checks Windows fallback directories and startManagedServer distinguishes uncached requested model", async () => {
	const tmpDir = makeTempDir("pi-win-bin-");
	try {
		const homeDir = path.join(tmpDir, "home");
		const localAppData = path.join(tmpDir, "localappdata");
		const desertantHome = path.join(tmpDir, "custom-home");
		const scoopShims = path.join(homeDir, "scoop", "shims");
		const programsDir = path.join(localAppData, "Programs", "desertant");
		fs.mkdirSync(scoopShims, { recursive: true });
		fs.mkdirSync(programsDir, { recursive: true });
		fs.mkdirSync(desertantHome, { recursive: true });

		const scoopDa = path.join(scoopShims, "da.exe");
		fs.writeFileSync(scoopDa, "stub");
		assert.equal(findDaBinary({ PATH: "" }, homeDir, "win32"), scoopDa);

		const localAppDa = path.join(programsDir, "desertant.exe");
		fs.writeFileSync(localAppDa, "stub");
		assert.equal(findDaBinary({ PATH: "", LOCALAPPDATA: localAppData }, homeDir, "win32"), localAppDa);

		const homeDa = path.join(desertantHome, "da.exe");
		fs.writeFileSync(homeDa, "stub");
		assert.equal(
			findDaBinary({ PATH: "", DESERTANT_HOME: desertantHome, LOCALAPPDATA: localAppData }, homeDir, "win32"),
			homeDa,
		);

		// Distinguish "Model '<requested>' is not cached" from "No cached Desert Ant language models found".
		const fakeDa = path.join(tmpDir, "fake-da");
		fs.writeFileSync(
			fakeDa,
			`#!/usr/bin/env node
console.log(JSON.stringify([{ id: "qwen3.5-4b", name: "Qwen3.5 4B", localPath: "/tmp/q.antk", runnableHere: true }]));
`,
			{ mode: 0o755 },
		);
		const emptyReg = path.join(tmpDir, "reg");
		fs.mkdirSync(emptyReg, { recursive: true });
		const offlineFetch = async () => {
			throw new Error("offline");
		};
		await assert.rejects(
			() =>
				startManagedServer({
					model: "gemma-4-e4b",
					daBin: fakeDa,
					env: { ...process.env, DESERTANT_CACHE: tmpDir },
					registryDir: emptyReg,
					fetchImpl: offlineFetch,
				}),
			/Model 'gemma-4-e4b' is not cached/,
		);

		const fakeDaEmpty = path.join(tmpDir, "fake-da-empty");
		fs.writeFileSync(fakeDaEmpty, `#!/usr/bin/env node\nconsole.log("[]");\n`, { mode: 0o755 });
		await assert.rejects(
			() =>
				startManagedServer({
					daBin: fakeDaEmpty,
					env: { ...process.env, DESERTANT_CACHE: tmpDir },
					registryDir: emptyReg,
					fetchImpl: offlineFetch,
				}),
			/No cached Desert Ant language models found/,
		);
	} finally {
		fs.rmSync(tmpDir, { recursive: true, force: true });
	}
});

test("/desert-ant command handles status, refresh, start, mismatched running model, stop, and usage", async () => {
	const agentDir = makeTempDir("pi-cmd-agent-");
	const registryDir = makeTempDir("pi-cmd-reg-");
	try {
		const commands = new Map();
		const events = new Map();
		const fakePi = {
			registerProvider() {},
			on(event, fn) {
				events.set(event, fn);
			},
			registerCommand(name, def) {
				commands.set(name, def);
			},
		};

		let liveServer = null;
		let stopped = false;
		await desertAntExtension(fakePi, {
			env: { DESERTANT_AUTOSTART: "0" },
			agentDir,
			registryDir,
			discoverFn: async () => liveServer,
			startFn: async ({ model }) => {
				if (liveServer) {
					return { server: liveServer, managed: false, pid: liveServer.pid, stop: async () => {} };
				}
				const servedModel = model || "qwen3.5-4b";
				liveServer = {
					url: "http://127.0.0.1:11437",
					displayUrl: "http://127.0.0.1:11437",
					pid: 7777,
					health: { status: "ok", model: servedModel, context_window: 32768 },
					piModels: toPiModels([{ id: servedModel, context_window: 32768 }], { context_window: 32768 }, "http://127.0.0.1:11437"),
					source: "managed",
				};
				return {
					server: liveServer,
					managed: true,
					pid: 7777,
					stop: async () => {
						stopped = true;
						liveServer = null;
					},
				};
			},
		});

		const cmd = commands.get("desert-ant");
		assert.ok(cmd);

		const notes = [];
		let registryRefreshes = 0;
		const ctx = {
			ui: {
				notify(msg, level) {
					notes.push({ msg, level });
				},
			},
			modelRegistry: {
				async refresh() {
					registryRefreshes++;
				},
			},
		};

		// status when offline
		await cmd.handler("status", ctx);
		assert.equal(notes.at(-1).level, "warning");
		assert.match(notes.at(-1).msg, /No running da serve/);

		// invalid model spec rejected
		await cmd.handler("start --public", ctx);
		assert.equal(notes.at(-1).level, "error");
		assert.match(notes.at(-1).msg, /Invalid model specifier/);

		// start managed server
		await cmd.handler("start qwen3.5-4b", ctx);
		assert.equal(notes.at(-1).level, "info");
		assert.match(notes.at(-1).msg, /Started da serve \(qwen3\.5-4b\)/);

		// status when online and managed
		await cmd.handler("status", ctx);
		assert.equal(notes.at(-1).level, "info");
		assert.match(notes.at(-1).msg, /managed by Pi/);

		// start with a different model warns clearly instead of silently hiding the mismatch
		await cmd.handler("start gemma-4-e4b", ctx);
		assert.equal(notes.at(-1).level, "warning");
		assert.match(notes.at(-1).msg, /already running.*qwen3\.5-4b.*instead of gemma-4-e4b/);

		// refresh reports models
		await cmd.handler("refresh", ctx);
		assert.equal(notes.at(-1).level, "info");
		assert.match(notes.at(-1).msg, /Refreshed Desert Ant/);

		// stop stops managed server
		await cmd.handler("stop", ctx);
		assert.equal(stopped, true);
		assert.equal(notes.at(-1).level, "info");
		assert.match(notes.at(-1).msg, /Stopped the Pi-managed/);

		// stop when not managed warns
		await cmd.handler("stop", ctx);
		assert.equal(notes.at(-1).level, "warning");
		assert.match(notes.at(-1).msg, /left running/);

		// unknown subcommand prints usage
		await cmd.handler("bogus", ctx);
		assert.match(notes.at(-1).msg, /Usage: \/desert-ant/);
		assert.ok(registryRefreshes >= 3);
		assert.equal(typeof events.get("session_shutdown"), "function");
	} finally {
		fs.rmSync(agentDir, { recursive: true, force: true });
		fs.rmSync(registryDir, { recursive: true, force: true });
	}
});
