# desert-ant-cli, for agents working on this repo

A Swift command-line tool, local LLM server, offline web chat, and MCP server that runs Desert Ant Labs models on device, built on `desert-ant-core`. The binary is `desertant` (alias `da`).

## Layout

- `manifest.json` and `VERSION` at the root are the vendored catalog and CLI version. `Tools/embed` compiles `manifest.json`, `VERSION`, `llms.txt`, `docs/*.md`, `templates/*.yml`, `integrations/`, and everything under `web/` into `Sources/DesertAntCLI/Generated/Embedded.swift` so the binary ships as one self-contained file. Never edit `Embedded.swift` by hand; re-run `Tools/embed` whenever docs, templates, or `web/` assets change.
- `Sources/DesertAntCLI/Discovery/` reads the catalog from `Embedded.swift`. All discovery is manifest-driven; do not hand-copy facts the manifest already states.
- `Sources/DesertAntCLI/Run/` is the per-model specialist layer: `ModelRunner.swift` (protocol), `Registry.swift` (id-to-runner map), `Adapters/` (one file per model), `Execute.swift` (input, download, run), plus `run` and the ergonomic verbs. A runner declares its `options` once; `schema`, `run --option`, and the verbs all read that list.
- `Sources/DesertAntCLI/LLM/` is the local language model, chat, server, benchmark, and workspace editing stack:
  - `LLMCatalog.swift`, `LLMRuntime.swift`, `LLMRun.swift`, `LLMChatCommand.swift`, `LLMServe.swift`, `ServeConfig.swift`, `ServeUI.swift`, `LLMBenchmark.swift`, `LLMCode.swift`.
  - `WorkspaceScope.swift`: single-folder sandbox (`--dir`), symlink jailing, secret-file denylist, outline/sliced reads, search with context, and targeted edit/write planning and TOCTOU apply.
  - `WorkspaceDiff.swift`: O(N) prefix/suffix + Myers diff engine, line anchors, closest-match recovery hints, and exact changed line spans.
  - `WorkspaceOutline.swift`: Markdown heading outlines (with section end lines and word counts), document reading stats, and code declaration outlines.
  - `WorkspaceLocks.swift`: persistent per-workspace line/range locks (`locks.json`) plus inline `da:lock` / `da:unlock` markers, overlap detection, and automatic line shifting after edits.
  - `WorkspaceEditHistory.swift`: durable disk-backed `.before`/`.after` snapshots stored outside the user's folder, TOCTOU `revert`, and non-destructive `restore` (saves a safety backup before restoring).
  - `WorkspaceAgents.swift`: discovers, injects, and scaffolds root `AGENTS.md` workspace instructions for `da chat`, `da run`, and `da serve`.
  - `ToolPermissions.swift` and `ToolExecutor.swift`: unified approval prompt, ANSI/control-char sanitization, word-wrapped diff previews, session grants, hard lock-override gate (`forcePrompt`), and non-TTY refusal.
  - `WebFetch.swift`: opt-in `--web` / `/web` HTML reader with private/loopback IP blocking and per-redirect checks.
- `Sources/DesertAntCLI/MCP/` is the modular stdio MCP server (`MCPTypes`, `MCPProvider`, `MCPTransport`, `MCPServer`, `MCPSpecialistToolsProvider`, `MCPLLMToolsProvider`, `MCPCatalogResourcesProvider`, `MCPCommand`).
- `Sources/DesertAntCLI/Terminal/` is the brand look: 16-color ANSI, tables, streaming Markdown, and live prompts. Painting is off when output is piped, `NO_COLOR` is set, `--no-color` is passed, or `--json` is on.
- `Sources/DesertAntCLI/Clipping/` is the clips pipeline (`ClipPipeline`, `Transcriber`, `MediaCutter`). It shares only `Output`, `Progress`, and `Destination` with the CLI.
- `Sources/DesertAntCLI/IO/Inputs.swift` expands paths and folders for file verbs; `Destination.swift` enforces the no-overwrite file policy (`name-2.ext` unless `--force`).
- `Sources/DesertAntCLI/Schema/` emits the agent tool catalog (`desertant schema --json`).
- `web/` holds the zero-dependency offline Web Chat ES modules (`index.html`, `chat.css`, `theme.css`, `js/app.js`, `js/markdown.js`, `js/workspace-pane.js`, `js/tools.js`, `js/benchmark.js`, `js/studio.js`, fonts, icons).
- `integrations/` holds the Claude Code, Codex, and Pi adapters (`desertant skills`).

## Security and editing invariants (do not break)

1. **Every mutating tool goes through plan, preview, approval, and TOCTOU apply.** Never bypass `ToolExecutor` in CLI or `POST /v1/workspace/plan` + `POST /v1/workspace/apply` in `LLMServe.swift`. Direct `POST /v1/workspace/workspace_edit_file` and `POST /v1/workspace/workspace_write_file` must stay blocked (`403`).
2. **Locked lines always prompt.** When `touchedLocks` is non-empty, `ToolAction.forcePrompt` must be `true`. `ToolPermissions` and Web Chat must never auto-apply a lock-touching edit even when the file has a session grant, and must never insert a session grant from an override.
3. **Never pollute the user's folder or lose user data.** Backups and `locks.json` live under `WorkspaceStateDirectory` (`Application Support/desertant/workspaces/<slug>-<hash>/` on macOS, `~/.local/state/desertant/workspaces/...` on Linux, `%LOCALAPPDATA%\desertant\workspaces\...` on Windows) with `0700`/`0600` permissions. All writes are atomic (`WorkspaceScope.writeAtomically`), and restoring an older snapshot records a backup of the current bytes first.
4. **Workspace isolation and secret blocking.** Every read, search, edit, save, lock, and revert resolves symlinks through `WorkspaceScope.resolve` / `resolveForWrite`, blocks traversal outside `rootURL`, blocks writing to the home directory or filesystem root, and blocks secret/credential files (`.env`, private keys, `.git`, etc.).
5. **Terminal and browser hardening.** Always sanitize untrusted text (`TerminalApprovalPrompt.sanitize`) before printing ANSI colors in approval prompts. Keep `ServeRequestGuard` enforcing allowed `Host` and same-origin checks on all non-open-inference routes, and keep `WebFetch` blocking private/loopback/link-local addresses across every redirect.
6. **MCP read-only discipline.** In `--read-only` or non-writable workspace mode, `MCPSpecialistToolsProvider` must block tools and flags that write sibling files (`clear`, non-`select-only` `clips`, `voz` `--srt`/`--vtt`/`--txt`, `eye` `--crop`/`--thumbnail`, `who` `--output`).

## How a model reaches the CLI

Discovery is driven entirely by `manifest.json`, vendored from the core ref in `CORE_REF` and compiled into the binary, so a new specialist model in core is discoverable once `Tools/sync-manifest` runs. Running a specialist takes one adapter file under `Run/Adapters/`, listed in `Registry.swift`. Language models are registered in `Sources/DesertAntCLI/LLM/LLMCatalog.swift`.

## Docs and web assets

- `llms.txt` is the index; `docs/` holds the pages written for both people and agents.
- `Tools/embed` compiles `docs/`, `templates/`, `integrations/`, and `web/` into `Embedded.swift`. Always run `Tools/embed` after editing any of those files (`Tools/check` fails if `Embedded.swift` is stale).
- After any code change that adds, removes, or changes a command, flag, API route, tool, or Web Chat control, review `README.md`, `llms.txt`, `docs/`, and `integrations/` (Claude, Codex, and Pi) to keep every doc and skill accurate, then re-run `Tools/embed`.
- `docs/json.md` is a contract: when a command's `Encodable` result changes, update that page in the same commit, and never change an existing key's meaning or type within a major version.
- When editing `web/js/*.js`, run `node --check web/js/*.js` before `Tools/embed` and keep zero external runtime dependencies (offline-first).

## Build rules

Write to stderr with `Terminal.writeError`, never `FileHandle.standardError`. On Windows, core's LiteRT log capture closes the stderr handle that `FileHandle` keeps from its first use, and the next write crashes. `RELEASING.md` covers the Windows package, installer, and tools.

Core's `Tools/dal.sh` moves to core's root when sourced. Only ever source it inside a subshell that hands back a value (see how `Tools/check` vendors the kernels).

## Adding a model

1. Add its product to `Package.swift` (gate Apple-only models behind `#if canImport`).
2. Write `Run/Adapters/<Name>Runner.swift`: id, input kind (text, file, or image), options, and a `run` that emits a typed `Encodable` under `--json` and a plain line otherwise. Numbers stay numbers in JSON; never stringify a confidence.
3. List it in `Registry.swift`, and add a verb in `Verbs.swift` if the model earns one.

Discovery, `info`, `pull`, and `schema` pick the model up with no further work. Tests assert every runner has a live-Swift manifest entry and unique option names.

## Voice, release notes, commits, and PRs

Follow the Desert Ant Labs voice guide, [VOICE.md](https://github.com/Desert-Ant-Labs/brand/blob/main/VOICE.md), for every user-facing string, doc, release note, comment, commit message, and PR body:

- No em dashes or en dashes anywhere (`Tools/check` fails on dashes in copy). Use hyphens, commas, parentheses, or separate sentences.
- Use straight quotes and apostrophes (`'` and `"`), not curly ones.
- US spelling, units against the number (`541MB`, `2ms`), sentence case, no label-colon openers, no exclamation marks in prose. Emoji are model output, never prose.
- Prose uses contractions; an error or status message uses the full form ("could not reach GitHub", "did not decode").
- **Release notes (`release-notes/<version>.md`):** Keep bullets short, plain, and focused on what the user can do or what stopped breaking. Avoid internal type names, implementation jargon, or compound multi-clause bullets. One physical line per bullet. Open with the `desert-ant-core` (and Ant Kernels, if bumped) version it follows, and end with the standard install/update line.
- **Commits and PRs:** Use Conventional Commits (`type(scope): subject`, header under 100 chars). Keep PR bodies short and describe what changed and what you ran. Keep commits, PRs, docs, and release notes focused on public changes, without internal links or private details.

## Commands and testing

- `DESERT_ANT_CORE=/path/to/desert-ant-core Tools/check` (or `mise run check`) is what CI runs: verifies `Embedded.swift` is up to date, builds, runs all unit tests, checks `manifest.json` against sibling core, and enforces zero dashes in copy.
- `node --check web/js/*.js` validates browser JS modules quickly.
- Never push, open a pull request, or tag a release on public `Desert-Ant-Labs/desert-ant-cli` without explicit approval from the repo owner.
- Before tagging a release (`Tools/release`), push the branch or `main` and wait for the `ci` workflow to pass on all targets (`darwin-arm64`, `linux-x86_64`, `linux-arm64`, `windows-x86_64`, and `npm`), since local checks on macOS do not compile `#if os(Windows)` or Linux blocks.
- Never judge speed from a debug build. `swift build` and `swift run` are `-Onone`, and core's DSP, tokenizers, and SHA-256 verification run 50-100x slower there. Time things with `swift build -c release` or `Tools/install`. The first load of a model on a machine also specializes it for the Neural Engine; the second run is the real number.
