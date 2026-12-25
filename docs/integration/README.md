# Desert Ant CLI integration specification

External apps, editors, and terminal clients can integrate with `da` by reading and writing its on-disk files directly instead of typing slash commands into a running `da chat` terminal. This specification defines path discovery, file schemas, concurrent write rules, file watching, versioning, and conformance checks.

## 1. Path discovery

Clients should not reimplement workspace slugging, FNV-64 hashing, platform base folders, or case normalization. Call `da paths --json` to resolve every path for a working folder:

```sh
da paths --json --dir /path/to/workspace
```

When `--dir` is omitted, `da paths --json` resolves the current working directory. Pass `--no-dir` to query global paths with `"workspace": null`.

The command prints one JSON object conforming to [schemas/paths.schema.json](schemas/paths.schema.json) and exits 0 without loading any model.

```json
{
  "schemaVersion": 1,
  "cliVersion": "1.3.0",
  "platform": "macos",
  "cacheDir": "/Users/you/.cache/desert-ant",
  "configDir": "/Users/you/.config/desertant",
  "stateRootDir": "/Users/you/Library/Application Support/desertant/workspaces",
  "statusDir": "/Users/you/.cache/desert-ant/status",
  "sessionsDir": "/Users/you/.cache/desert-ant/sessions",
  "serversDir": "/Users/you/.cache/desert-ant/servers",
  "globalPermissionsFile": "/Users/you/.config/desertant/permissions.json",
  "globalCommandsDir": "/Users/you/.config/desertant/commands",
  "workspace": {
    "root": "/Users/you/Notes",
    "canonicalRoot": "/Users/you/Notes",
    "stateKey": "Notes-4e8a1b2c3d4f5061",
    "stateDir": "/Users/you/Library/Application Support/desertant/workspaces/Notes-4e8a1b2c3d4f5061",
    "locksFile": "/Users/you/Library/Application Support/desertant/workspaces/Notes-4e8a1b2c3d4f5061/locks.json",
    "permissionsFile": "/Users/you/Library/Application Support/desertant/workspaces/Notes-4e8a1b2c3d4f5061/permissions.json",
    "historyDir": "/Users/you/Library/Application Support/desertant/workspaces/Notes-4e8a1b2c3d4f5061/history",
    "historyIndexFile": "/Users/you/Library/Application Support/desertant/workspaces/Notes-4e8a1b2c3d4f5061/history/index.json",
    "historyBlobsDir": "/Users/you/Library/Application Support/desertant/workspaces/Notes-4e8a1b2c3d4f5061/history/blobs",
    "sessionFolderKey": "--Users-you-Notes--",
    "sessionFolderDir": "/Users/you/.cache/desert-ant/sessions/--Users-you-Notes--",
    "commandsDir": "/Users/you/Notes/.desertant/commands"
  }
}
```

Path resolution rules encapsulated by `da paths --json`:

- `cacheDir` honors the `DESERTANT_CACHE` environment override and defaults to `~/.cache/desert-ant`.
- `stateRootDir` uses `~/Library/Application Support/desertant/workspaces` on macOS, `$LOCALAPPDATA\desertant\workspaces` on Windows, and `$XDG_STATE_HOME/desertant/workspaces` (default `~/.local/state/desertant/workspaces`) on Linux.
- `stateKey` hashes the symlink-resolved canonical workspace path (lowercased on macOS and Windows, case-sensitive on Linux) with 64-bit FNV-1a and prefixes a sanitized folder slug (up to 32 Unicode alphanumeric, `-`, or `_` characters).
- `sessionFolderKey` replaces path separators and drive colons with `-`, wrapped in `--...--`.

## 2. Files, ownership, and schemas

Every integration file has a JSON Schema (Draft 2020-12) in [schemas/](schemas/) with an explicit `schemaVersion`, an ownership rule, and an example. Every schema sets `"additionalProperties": true`.

| File | Location | Schema | Who may write |
| --- | --- | --- | --- |
| Paths discovery | `da paths --json` stdout | [paths.schema.json](schemas/paths.schema.json) | CLI only |
| Commands and skills list | `da chat --list-commands --json` stdout | [commands.schema.json](schemas/commands.schema.json) | CLI only |
| Live chat status | `<statusDir>/<pid>.json` | [status.schema.json](schemas/status.schema.json) | CLI only (clients read) |
| Session transcript | `<sessionFolderDir>/<ts>_<id>.jsonl` | [transcript.schema.json](schemas/transcript.schema.json) | CLI; clients append-only |
| Content locks | `<stateDir>/locks.json` | [locks.schema.json](schemas/locks.schema.json) | CLI and clients |
| Workspace permissions | `<stateDir>/permissions.json` | [permissions.schema.json](schemas/permissions.schema.json) | CLI and clients |
| Global permissions | `<globalPermissionsFile>` | [permissions-global.schema.json](schemas/permissions-global.schema.json) | CLI and clients |
| Edit history index and blobs | `<stateDir>/history/index.json`, `blobs/*` | [history-index.schema.json](schemas/history-index.schema.json) | CLI; clients may read and restore |
| Custom skills | `<commandsDir>/*.md`, `<globalCommandsDir>/*.md` | [skill.schema.json](schemas/skill.schema.json) | CLI, clients, and users |
| Server registry | `<serversDir>/<pid>.json` | [server.schema.json](schemas/server.schema.json) | CLI only (clients read) |

### Unknown-field preservation

Every writer (both the CLI and external clients) must preserve JSON fields it does not recognize at both the top-level object and inside nested entry objects (such as elements of `locks`, `rules`, and `entries`). Read the raw JSON object, update only the fields you own, and write the remaining keys back unchanged. Preserving unknown keys lets newer CLI versions and external clients share the same state directory without wiping each other's metadata.

### Content locks (`locks.json`)

Locks protect content verbatim, not fixed line numbers.

- Each persisted lock entry in `locks.json` stores `lockedText`, the exact lines of `startLine..endLine` joined by `\n` (no trailing newline).
- Models may add, edit, or reorganize text above and below a locked block. When `lockedText` is non-null, overlap checks match against `lockedText` directly (falling back to `startLine..endLine` only when `lockedText` is `null` on legacy entries). As an implementation requirement, `WorkspaceLockStore.expectedLines` must prefer `lockedText` before slicing `beforeLines[startLine-1..<endLine]` so external edits that shift lines above a lock still match the locked content accurately.
- When an edit leaves `lockedText` intact verbatim in the updated file (with at least as many exact occurrences as before), the edit does not trigger a lock confirmation.
- After any edit, the CLI tracks `lockedText` to its closest exact occurrence in the updated file and rewrites `startLine` and `endLine` in `locks.json`.
- If an edit modifies, splits, or deletes `lockedText`, confirmation is always required even when `autoEdit` or an allowlist rule matches.
- External clients creating new locks should always populate `lockedText` from the file's current `startLine..endLine` content and compute `anchorText` as the first non-empty preview line (up to 72 characters).
- Inline source markers (`<!-- da:lock --> ... <!-- da:unlock -->`, `// da:lock`, `# da:lock`) are parsed from the file on each check and are not stored in `locks.json`.

### Permissions (`permissions.json`)

Workspace permissions are stored outside the working folder in `<stateDir>/permissions.json` so untrusted repositories cannot grant themselves write or command permissions.

- `autoEdit` controls whether unlocked and unprotected files can be edited without confirmation. Content locks, protected paths, and destructive Git actions always prompt.
- `rules` holds `{ "kind", "pattern" }` allowlist entries (`write`, `network`, or `command`). As an implementation requirement, `PermissionStore.loadProject` must sanitize loaded rules and drop forbidden patterns (`git:commit`, `git:checkout`, `git:discard`, `git:stash`, `run:*`, dangerous shell patterns, or paths containing `..`) even if a client writes them directly to disk.
- `protectedPaths` holds workspace-relative file paths or globs (such as `chapters/final/**` or `pricing.md`) that always ask for confirmation before editing, even when `autoEdit` or a broader allowlist rule matches. Built-in protected paths (`**/AGENTS.md`, `**/CLAUDE.md`, `.desertant/**`, `.github/workflows/**`, `**/.gitlab-ci.yml`, `**/Jenkinsfile`, package manifests and lockfiles such as `Package.swift`, `package.json`, `Cargo.toml`, `pyproject.toml`, `go.mod`, `Gemfile`, `Dockerfile`, `Makefile`, `**/*.entitlements`, and `.obsidian/**`) apply in addition to this list.
- Secret files (such as `.env`, `.env.*`, `*.pem`, `*.key`, `id_rsa*`, `id_ed25519*`, and `secrets.*`) are hard-blocked by the workspace sandbox and cannot be read or written even with confirmation.
- Global permissions are stored at `<globalPermissionsFile>` and conform to [schemas/permissions-global.schema.json](schemas/permissions-global.schema.json) (`alwaysAllowWeb`).

### Session transcripts (`sessions/--<folder>--/*.jsonl`)

Each chat writes one UTF-8 line-delimited JSON file flushed line by line.

- Every line is a single JSON object terminated by `\n` with `type`, `id`, and ISO-8601 UTC `timestamp`.
- Clients tail the file by byte offset for live updates. Both the CLI (`ChatTranscript.Writer`) and any external client appending records (such as `session_info` to rename a session or offline turn sync) must acquire `<transcript>.lock`, seek to EOF, write complete newline-terminated lines, flush, and release the lock. Never rewrite or truncate existing lines in place.
- User records include an optional `mentions` array listing every resolved `@file` and `@file#Heading` attachment (`token`, `path`, `heading`, `lineRange`, `bytes`, `truncated`) so clients can render attached context badges without re-parsing the prompt text.

### Edit history (`history/index.json` and `blobs/`)

Every applied workspace mutation records an entry in `<stateDir>/history/index.json` and stores exact pre-edit and post-edit bytes in `<stateDir>/history/blobs/<id>.before` (when `existedBefore` is `true`) and `<stateDir>/history/blobs/<id>.after`.

Clients restoring a snapshot directly must save a safety backup before touching the workspace file:

1. Validate `id` against `^[A-Za-z0-9_-]{1,64}$` and confirm `relativePath` resolves strictly inside the workspace root with no `..`, hard-denied secret path components, or symlink escapes.
2. Verify `blobs/<id>.before` exists when `existedBefore` is `true`.
3. Under `history/index.json.lock`, record a safety snapshot of the workspace file's current bytes in `blobs/` and `history/index.json` (`toolName: "client_restore"`) before modifying the workspace file.
4. Atomically write the restored bytes from `blobs/<id>.before` over the target file (or remove the newly created file when `existedBefore` is `false`).

### Custom skills (`.desertant/commands/*.md` and `~/.config/desertant/commands/*.md`)

Custom skills are plain UTF-8 Markdown files (maximum 32KB, maximum 64 files per scope, regular files only, no symlinks or FIFOs) with an optional frontmatter block:

```markdown
---
description: Turn raw notes into concise release bullets
category: writing
mode: plan
arguments: "[@file or notes]"
---
Turn these notes into concise, active-voice release bullets.

$ARGUMENTS
```

- The filename stem (lowercased) is the slash name (`release-bullets.md` becomes `/release-bullets`). Names must start with a letter and be at most 32 characters (`^[a-z][a-z0-9_-]{0,31}$`).
- Neither project nor user skills can shadow reserved CLI slash commands. Project skills in `.desertant/commands/` cannot shadow built-in starter skills (`proofread`, `tighten`, `outline`, `summarize`, `review`, `explain`) or personal global user skills in `~/.config/desertant/commands/`. Global user skills may override built-in starter skills.
- `mode` may only be `plan` (read-only). Custom skills can never escalate to `auto-edit`.
- [schemas/skill.schema.json](schemas/skill.schema.json) defines the canonical parsed representation shared by the CLI, Web Chat, and external clients.

### Server registry (`servers/<pid>.json`)

`da serve` writes `<serversDir>/<pid>.json` on startup (mode `0600`) and removes it on exit. Clients discovering a server must:

1. Verify `pid` is alive and matches the `<pid>.json` filename.
2. Call `GET <directURL>/health` and verify the response includes header `X-Desert-Ant-Server: 1` before trusting the endpoint.
3. Prefer `servers/<pid>.json` over probing default port `11437`.

## 3. Concurrent write rules

Every mutable JSON file (`locks.json`, `permissions.json`, `history/index.json`) follows four mandatory rules for both the CLI and external clients:

1. Acquire an exclusive lock on a sibling lock file (`locks.json.lock`, `permissions.json.lock`, `history/index.json.lock`) before reading to modify. Open lock files with `O_NOFOLLOW` on POSIX so symlinks are refused. Use non-blocking lock attempts (`flock(LOCK_EX | LOCK_NB)` on POSIX; `LockFileEx(LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY)` on Windows) in a short backoff loop with a 2s timeout, and keep critical sections under 50ms. Never unlink the lock file while holding it.
2. Write serialized UTF-8 JSON to a temporary file created in the same directory with mode `0600` at open time (`O_CREAT | O_EXCL | O_NOFOLLOW` on POSIX, parent directories `0700`), flush (`fsync` where supported), and atomically replace the target (`rename(2)` on POSIX; `MoveFileExW` with `MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH` and brief retry on `ERROR_SHARING_VIOLATION` on Windows). Readers never observe a truncated or partially written JSON file.
3. Re-read `locks.json` and `permissions.json` from disk before every edit check and before every mutation write. Today `WorkspaceLockStore` loads `locks.json` once at startup and rewrites it from memory, which overwrites or misses locks written by an external client. Reloading under the lock file before every check and every write merges concurrent CLI and client edits cleanly.
4. Preserve unknown JSON keys at both top-level and nested entry levels when writing back.

## 4. Live change detection

A running `da chat` or `da serve` process watches the active workspace's `locks.json`, `permissions.json`, `<globalPermissionsFile>`, `<commandsDir>`, and `<globalCommandsDir>` so external client writes take effect immediately:

- Watch parent directories with OS file notifications (`DispatchSource.makeFileSystemObjectSource` / `kqueue` on macOS, `inotify` on Linux, `ReadDirectoryChangesW` on Windows) so atomic renames trigger reliably. When `<commandsDir>` (`.desertant/commands`) does not exist yet at startup, watch the workspace root or fall back to periodic `stat()` checks until it is created. Pair the watcher with a lightweight `stat()` mtime and inode check before every tool approval or edit check so coalesced or missed events never leave stale state.
- Apply any lock, allowlist rule, `autoEdit` toggle, or `protectedPaths` entry written by a client to the very next model edit or tool check without restarting `da chat` or typing a slash command.
- Reload changed files within 250ms, reconcile in-memory session state (`autoEdit`, `mode`, `projectAllowRules`, `protectedPaths`, `locks`, and `skills`), and atomically rewrite `status/<pid>.json`.
- Update `mode` from `permissions.json.autoEdit` only when `permissions.json.autoEdit` changed from its previous on-disk value, so unrelated client edits (such as updating `protectedPaths`) do not clear a session-only `/auto-edit on` setting. When `permissions.json.autoEdit` changes to `true` on a writable workspace outside `plan` mode, switch `mode` to `"auto-edit"`. When it changes to `false` while in `"auto-edit"`, return `mode` to `"ask"`.

## 5. Versioning and capabilities

External clients should gate behavior on explicit capability strings rather than parsing `cliVersion` ranges.

### `cliVersion` and `capabilities`

Both `status/<pid>.json` and `da chat --list-commands --json` include:

- `schemaVersion`: integer `1`.
- `cliVersion`: exact semantic version string of the running `da` binary (for example `"1.3.0"`).
- `capabilities`: sorted array of lowercase kebab-case strings describing supported integration behaviors.

The existing `da chat --capabilities --json` command continues to return its structured `features` object for legacy clients and also exposes the same sorted `capabilities` array for parity with `status/<pid>.json` and `da chat --list-commands --json`.

Defined capability identifiers for schema version 1:

| Capability | Meaning |
| --- | --- |
| `background-check` | `check_start` and `check_end` records, and `check` and `checkEnabled` in the status file |
| `content-anchored-locks` | Locks track `lockedText` across line shifts rather than pinning fixed line numbers |
| `context-noop-skip` | `/context <size>` skips reloading the model when the active context window already matches |
| `direct-locks-write` | CLI locks, re-reads before check/write, and preserves unknown fields on `locks.json` |
| `direct-permissions-write` | CLI locks, re-reads before check/write, and preserves unknown fields on `permissions.json` |
| `live-file-watch` | Running `da chat` watches `locks.json`, `permissions.json`, and `commands/` and refreshes `status/<pid>.json` |
| `paths-discovery` | `da paths --json [--dir <folder>]` is available |
| `queue-recall` | Pressing Up with an empty draft during a turn recalls all queued messages into the draft and clears `queued` |
| `status-locks` | `status/<pid>.json` includes the active `locks` array |
| `transcript-mentions` | Transcript `user` records include resolved `mentions` |
| `undo-restores-files` | `/undo` restores the files that `da` wrote in the last turn |

### Compatibility policy

- Within a `schemaVersion`, changes are strictly additive: new optional fields, new transcript record `type` values, and new `capabilities` strings may be added under `schemaVersion: 1`, while existing required fields keep their type and meaning.
- Any field scheduled for removal is marked deprecated in the schema and release notes for at least two minor releases before a `schemaVersion` bump removes it.
- Legacy files from CLI 1.2.0 and earlier migrate cleanly:
  - `locks.json` and `history/index.json`: readers accept both the versioned envelope (`{ "schemaVersion": 1, "locks": [...] }` and `{ "schemaVersion": 1, "entries": [...] }`) and legacy bare arrays (`[...]`). Writers emit the versioned envelope once `direct-locks-write` is enabled.
  - `status/<pid>.json`: emits both `schemaVersion: 1` and legacy `schema: 1`.
  - `permissions.json` and global `permissions.json`: emit both `schemaVersion: 1` and legacy `version: 1`.
  - `sessions/.../*.jsonl` `session` header: emits both `schemaVersion: 1` and legacy `version: 1`.
  - `servers/<pid>.json`: emits `schemaVersion: 1`; readers treat a missing `schemaVersion` as `1`.

## 6. Direct file writes versus slash commands

Once `direct-locks-write`, `direct-permissions-write`, and `live-file-watch` appear in `capabilities`, external clients should split control into two channels:

- Direct file writes (no terminal injection):
  - Locking and unlocking content (`locks.json`)
  - Toggling `autoEdit`, editing allowlist rules, and updating `protectedPaths` (`permissions.json`)
  - Creating, editing, or deleting custom skills (`.desertant/commands/*.md`, `~/.config/desertant/commands/*.md`)
  - Reading edit snapshots and restoring backups (`history/index.json` and `blobs/`)
  - Reading live state (`status/<pid>.json`, `servers/<pid>.json`, `sessions/.../*.jsonl`)
- Slash commands for conversational or runtime actions:
  - Switching active chat mode temporarily (`/mode plan`, `/mode ask`, `/plan`)
  - Compacting, rewinding, or clearing conversation history (`/compact`, `/undo`, `/retry`, `/clear`; `/undo` also restores files written by `da`'s file tools or background corrections during that turn while leaving command-changed files untouched, and `/retry` rewinds conversation only without touching files)
  - Running skills (`/proofread`, `/tighten`, `/review`, custom `/<skill>`)
  - Switching models, editions, or context windows (`/model`, `/edition`, `/context`)

## 7. Conformance fixtures and `Tools/check`

[fixtures/](fixtures/) holds shared test vectors validated by both `desert-ant-cli` and external client test suites:

- [fixtures/paths.json](fixtures/paths.json) validated against [schemas/paths.schema.json](schemas/paths.schema.json)
- [fixtures/commands.json](fixtures/commands.json) validated against [schemas/commands.schema.json](schemas/commands.schema.json)
- [fixtures/status.json](fixtures/status.json) validated against [schemas/status.schema.json](schemas/status.schema.json)
- [fixtures/transcript.jsonl](fixtures/transcript.jsonl) validated line by line against [schemas/transcript.schema.json](schemas/transcript.schema.json)
- [fixtures/locks.json](fixtures/locks.json) validated against [schemas/locks.schema.json](schemas/locks.schema.json)
- [fixtures/permissions.json](fixtures/permissions.json) validated against [schemas/permissions.schema.json](schemas/permissions.schema.json)
- [fixtures/permissions-global.json](fixtures/permissions-global.json) validated against [schemas/permissions-global.schema.json](schemas/permissions-global.schema.json)
- [fixtures/history-index.json](fixtures/history-index.json) validated against [schemas/history-index.schema.json](schemas/history-index.schema.json)
- [fixtures/skill.md](fixtures/skill.md) and [fixtures/skill.parsed.json](fixtures/skill.parsed.json) validated against [schemas/skill.schema.json](schemas/skill.schema.json)
- [fixtures/server.json](fixtures/server.json) validated against [schemas/server.schema.json](schemas/server.schema.json)

`Tools/check` runs the zero-dependency validator on every commit:

```sh
python3 docs/integration/validate.py
```

Once the CLI implementation ships, Swift unit tests also assert that live CLI encoders produce output conforming to every schema, including round-trip unknown-field preservation tests.

## 8. Companion CLI behavior requirements

Two small runtime fixes accompany this integration contract:

1. Skip no-op `/context` reloads (`context-noop-skip`): when `/context <size>` (or `POST /v1/context`) resolves to the exact context window already active on the loaded session (for example `/context 64k` when `contextWindow == 65536` and `contextMode` matches), skip unloading and reloading the model, update `status/<pid>.json` immediately, and print a short confirmation line. Skipping unchanged reloads avoids 20s+ cold reloads on large models when a client syncs context settings.
2. Record `@mentions` on user transcript lines (`transcript-mentions`): when `da chat` resolves `@file` or `@file#Heading` mentions on a user turn, write the resolved array to `mentions` on the `user` JSONL record alongside the raw `text`. Clients reading the transcript can display attached file and section badges accurately on live and resumed chats.
