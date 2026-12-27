# Chat transcripts and harness integration

`da chat` writes a live JSONL transcript as each turn runs, uses single-key terminal approvals, and can share a running `da serve` instance so multiple sessions share one loaded model in memory.

External harnesses and local tools can tail the transcript file for structured history while reading the terminal screen for transient state (working indicator, approval buttons, and the composer status line). For the formal Draft 2020-12 JSON Schemas, atomic write rules, and conformance fixtures covering every file `da` reads and writes, see [docs/integration/README.md](integration/README.md).

## Discovery

Ask the CLI what it supports before enabling harness features. Both commands exit `0` immediately without loading model weights.

```sh
da chat --capabilities --json
da chat --list-commands --json
```

`--capabilities --json` returns:

```json
{
  "approval": {
    "keys": ["y", "a", "e", "p", "w", "n", "d"],
    "promptPrefix": "? ",
    "singleKey": true
  },
  "cliVersion": "1.2.0",
  "features": {
    "atMentions": true,
    "autoCompaction": true,
    "autoEdit": true,
    "cron": true,
    "escStop": true,
    "imagePathAttachments": true,
    "liveText": true,
    "liveTranscript": true,
    "noStartQuestions": true,
    "planMode": true,
    "projectAllowList": true,
    "protectedPaths": true,
    "queuedInput": true,
    "resumeById": true,
    "serverAutoDiscovery": true,
    "sessionNaming": true,
    "sharedServer": true,
    "singleKeyApprovals": true,
    "skills": true,
    "statusFile": true,
    "webAlwaysAllow": true,
    "workspaceRun": true
  },
  "flags": [
    "--resume",
    "--continue",
    "--fork",
    "--name",
    "--session-id",
    "--dir",
    "--no-dir",
    "--read-only",
    "--web",
    "--auto-edit",
    "--ask",
    "--allow-all",
    "--yolo",
    "--no-check",
    "--no-scout",
    "--allow-web",
    "--allow",
    "--max-rounds",
    "--command-timeout",
    "--server",
    "--no-server",
    "--list-commands",
    "--capabilities"
  ],
  "recordTypes": [
    "session",
    "session_info",
    "model_change",
    "thinking_level_change",
    "user",
    "thinking_delta",
    "thinking",
    "assistant_delta",
    "assistant",
    "tool_call",
    "approval_request",
    "approval_response",
    "tool_result",
    "turn_end",
    "check_start",
    "check_end",
    "context_compaction",
    "context_compaction_rollback",
    "history_rewind"
  ],
  "screen": {
    "narrowStatusLine": true,
    "workingMarker": "Working",
    "workingPrefix": "── "
  },
  "serverRegistryDirectory": "/Users/you/.cache/desert-ant/servers",
  "statusDirectory": "/Users/you/.cache/desert-ant/status",
  "statusSchemaVersion": 1,
  "transcriptDirectory": "/Users/you/.cache/desert-ant/sessions",
  "transcriptPathPattern": "<transcriptDirectory>/--<folder>--/<timestamp>_<sessionId>.jsonl",
  "transcriptVersion": 1
}
```

`--list-commands --json` returns `{ "schemaVersion": 1, "cliVersion": "...", "capabilities": [...], "commands": [...], "skills": [...] }`, generated from the same registries used by `/help`, `/skills`, and composer `/` autocomplete. Run `da paths --json [--dir <folder>]` to resolve every state and session path without reimplementing slug or FNV-64 rules.

## Starting, naming, and resuming sessions

```sh
# Start straight into the composer with zero questions (downloads if needed, then loads)
da chat qwen4-35b-a3b --dir ~/Notes --name "Notes review"

# Resume a specific chat on its original model, edition, and folder (tool calls included)
da chat --resume <session-id>

# Resume the most recent chat
da chat --continue

# Share a running `da serve` (or let `da chat` auto-discover one on this machine)
da chat qwen4-35b-a3b --dir ~/Notes --server http://127.0.0.1:11437
da chat qwen4-35b-a3b --dir ~/Notes --no-server
```

- `-n` / `--name <title>` sets the session title in the `session` header. Inside chat, `/rename <title>` (alias `/name`) updates the title and appends a `session_info` record.
- `--session-id <id>` sets an explicit session id (1 to 64 letters, digits, `-`, or `_`).
- `/new [title]` and `/clear` reset conversation context and open a fresh `.jsonl` file with a new `sessionId` and `session` header, keeping the earlier file on disk.
- `/sessions` and `--continue` read both `.jsonl` transcripts and legacy `<id>.json` files.

## Transcript file location

Every chat writes one line-delimited JSON file at:

```text
~/.cache/desert-ant/sessions/--<folder>--/<timestamp>_<sessionId>.jsonl
```

- `<folder>` is the canonical working folder path (or current directory with `--no-dir`), with leading and trailing slashes stripped and each `/`, `\`, or `:` replaced by `-`. For example, `/Users/you/Notes` becomes `--Users-you-Notes--`.
- `<timestamp>` is UTC ISO-8601 with `:` and `.` replaced by `-`, for example `2026-12-21T19-05-12-345Z`.
- Each record is a single JSON object terminated by `\n` and appended directly with an unbuffered OS write so tailing readers see every line immediately.
- Saved chats stay on disk until you remove them.
- Resuming an existing `.jsonl` session appends to that same file and writes a `session_info` record carrying the new `pid`.

## Record format (version 1)

Every record includes three envelope fields:

| Field | Type | Meaning |
| --- | --- | --- |
| `type` | string | Record kind (listed below). Readers should ignore unknown types. |
| `id` | string | Unique record identifier within the file. |
| `timestamp` | string | UTC ISO-8601 timestamp with milliseconds. |
| `turnId` | string (optional) | Present on all turn-scoped records (`user`, `thinking`, `assistant`, `tool_call`, `approval_request`, `approval_response`, `tool_result`, `context_compaction`, `turn_end`) so UIs can group multi-round turns deterministically. |

### `session`

Written at startup before the first prompt, and as line 1 of every new file opened by `/new` or `/clear`.

```json
{"cliVersion":"1.2.0","contextWindow":65536,"cwd":"/Users/you/Notes","displayName":"Qwen4 35B-A3B","edition":"silver","id":"r_0001_a1b2c3","model":"qwen4-35b-a3b","name":"Notes review","pid":48210,"serverURL":"http://127.0.0.1:11437","sessionId":"9f4c2a1b7d0e","systemPrompt":null,"thinkingLevel":"on","thinkingVisible":false,"timestamp":"2026-12-21T19:05:12.345Z","toolsEnabled":true,"type":"session","version":1,"webEnabled":false,"workspace":"/Users/you/Notes","workspaceMode":"rw"}
```

### `session_info`

Written on `/rename`, `/dir`, `/tools`, `/web`, or when resuming an existing `.jsonl` file with a new process `pid`. Only changed or relevant optional fields are set.

- `name`: updated session title
- `cwd`: updated working directory
- `workspace`: connected workspace folder path (or omitted when detached)
- `workspaceMode`: `"rw"` or `"ro"`
- `toolsEnabled`: boolean (when toggled)
- `webEnabled`: boolean (when toggled)
- `pid`: new process id on resume

### `model_change`

Written when switching models (`/model`) or editions (`/edition`).

- `model`, `displayName`, `edition` (`"silver"` or `"standard"`), `contextWindow`

### `thinking_level_change`

Written when toggling thinking (`/think on` or `/think off`).

- `thinkingLevel` (`"on"` or `"off"`), `thinkingVisible` (boolean)

### `user`

Written as soon as a user turn starts, before prefill completes.

- `text`: user prompt text (any inline image paths stay in the text unchanged)
- `attachments` (optional array): `{ path, displayPath, kind ("file" | "image"), mimeType, byteCount, truncated }`

For vision-capable models (such as Gemma 4, Qwen3.5, Qwen4, Ministral 3, and DiffusionGemma), any path in the message pointing to an existing `.png`, `.jpg`, `.jpeg`, `.gif`, `.webp`, or `.heic` file is automatically attached and recorded in `attachments` while keeping the original path in `text`. Missing files are left as plain text.

### `thinking_delta` and `thinking`

While a step generates reasoning text, `da chat` emits coalesced `thinking_delta` records (flushed at most every 200ms, or on each newline, whichever comes first), even when thinking is hidden on screen:

```json
{"id":"r_0012_a1b2c3","itemId":"i_0001_7c8d9e","text":"Checking notes.md\n","timestamp":"2026-12-21T19:05:13.100Z","turnId":"t_0001_ab12cd","type":"thinking_delta"}
```

When thinking finishes (before reply deltas, tool calls, or on Esc stop), `da chat` writes the complete `thinking` record carrying the same `itemId`:

- `itemId`: matches all `thinking_delta` records for this thought
- `text`: complete reasoning text so far
- `elapsedMs` (optional number): elapsed milliseconds for the thinking step

Readers that ignore `thinking_delta` still receive the full reasoning in `thinking`.

### `assistant_delta` and `assistant`

While a step streams reply Markdown, `da chat` emits coalesced `assistant_delta` records (flushed at most every 200ms, or on each newline, whichever comes first), strictly after any `thinking_delta` / `thinking` records for that step:

```json
{"id":"r_0013_b2c3d4","itemId":"i_0002_1a2b3c","text":"Updated `notes.md`.\n","timestamp":"2026-12-21T19:05:13.420Z","turnId":"t_0001_ab12cd","type":"assistant_delta"}
```

When the step ends (or stops on Esc), `da chat` writes the complete `assistant` record carrying the same `itemId`:

- `itemId`: matches all `assistant_delta` records for this reply
- `text`: complete raw Markdown string (thinking tags and tool-call framing removed)

Readers that ignore `assistant_delta` still receive the full reply in `assistant`.

### `tool_call`

Written immediately before a tool runs.

- `callId`: tool call identifier
- `tool`: tool name (for example `workspace_edit_file`, `web_search`, `web_fetch`, `desertant_redact`)
- `arguments`: parsed JSON value (object, never a double-encoded string)

### `approval_request`

Written immediately before blocking for user approval.

- `approvalId`: unique approval identifier
- `callId`: matching tool call id (when available)
- `tool`: tool name
- `kind`: `"write"`, `"network"`, or `"command"`
- `prompt`: exact `? ...` first line shown on screen (ANSI stripped)
- `scope`: session-grant scope (file path, host, or `run:<prefix>` command scope)
- `forcePrompt`: `true` when locked lines, protected paths, or high-risk commands require explicit one-time confirmation
- `choices`: array of `{ key, label, action }` where `action` is `"once"`, `"always"`, `"project"`, `"always_web"`, `"no"`, or `"expand"`
- `diff` (optional string): unified diff text when editing or writing a file

### `approval_response`

Written immediately when the approval finishes.

- `approvalId`, `callId`, `tool`
- `decision`: `"once"`, `"always"`, `"project"`, `"always_web"`, `"no"`, or `"unanswered"` (when stdin is not a TTY)
- `key` (optional string): key pressed (`"y"`, `"a"`, `"p"`, `"w"`, `"n"`, `"esc"`, `"ctrl-c"`, `"enter"`, `"eof"`)

### `tool_result`

Written immediately after a tool finishes (or is declined).

- `callId`, `tool`
- `text`: concise summary text shown under the tool call
- `payload` (optional string): raw JSON payload returned to the model
- `isError`: boolean
- `declined`: boolean (`true` when the user declined or no TTY was available)
- `elapsedMs`: number
- `edit` (optional object for applied workspace edits and writes):
  - `path`: relative file path inside the working folder
  - `startLine`, `endLine` (optional integers): 1-based changed line span
  - `addedLines`, `removedLines`: integers
  - `diff`: unified diff text
  - `snapshotId` (optional string): backup snapshot id for `/restore`

### `turn_end`

Written at the end of every turn, including stopped turns and errors.

- `stopReason`: `"done"`, `"stopped"`, `"error"`, `"length"`, or `"repetition"`
- `kept` (optional boolean): whether the turn was kept in conversation history
- `phase` (optional string): turn phase when ended
- `priorCheck` (optional string): outcome of the preceding turn's check, when one ran
- `error` (optional string): error detail when `stopReason` is `"error"`
- `usage`: `{ promptTokens, completionTokens, totalTokens, contextUsed, contextWindow }`
- `metrics` (optional): `{ decodeTokPerSec, promptTokPerSec, ttftMs, dirtyMemoryBytes }`

### `check_start`

Written before `turn_end` when the check of the answer starts (in the background, or synchronously on Windows / non-TTY sessions).

- `turnId`: the turn whose files are being checked
- `files`: list of workspace-relative paths under check

### `check_end`

Written when a check completes, stops, or is skipped after a turn that changed files.

- `turnId`: the turn that was checked or skipped
- `outcome`: `"agreed"`, `"corrected"`, `"unsure"`, `"stopped"`, or `"skipped"`
- `reason` (optional string): short code when `outcome` is `"skipped"` or `"stopped"`: `"too_big"`, `"not_callable"`, `"interrupted"`, `"no_guidance"`, `"failed"`, `"budget"`, or `"declined"` when the person kept the first version
- `files`: list of workspace-relative paths checked, updated, or skipped
- `changes`: array of `{ file, key, before, after }` (`key` is `null` for plain text; `before` and `after` are strings of at most 200 characters)
- `firstStepTtftMs` (optional number): time to first token of the check's first model call in milliseconds
- `unsure` (optional array): `{ file, key, values }` for each value the check isn't sure about, with the values it found, at most 200 characters each

### `context_compaction`

Written when older conversation turns are compacted (automatically near ~80% of the active context window, mid-turn between tool rounds, or manually via `/compact [instructions]`). Compaction is non-destructive: all earlier records stay intact in the `.jsonl` file, and `--resume` replays from the latest compaction summary plus kept and subsequent turns.

- `tokensBefore`, `tokensAfter`, `droppedMessages`, `contextWindow`
- `reason` (optional string): `"threshold"`, `"manual"`, or `"overflow"`
- `summary` (optional string): structured Markdown handoff (`Goal`, `Constraints & Preferences`, `Progress`, `Key Decisions`, `Next Steps`, `Critical Context`, plus `<read-files>` and `<modified-files>`)
- `readFiles`, `modifiedFiles` (optional string arrays): deterministic cumulative file lists extracted from tool calls
- `keptTurns` (optional integer): number of recent completed turns kept verbatim alongside the summary

### `history_rewind`

Written on `/undo` or `/retry`. `/undo` removes the last turn from conversation history and restores files that `da` wrote with its own file tools or background corrections during that turn (leaving files changed by shell commands untouched and naming them). `/retry` rewinds conversation history and regenerates the reply without modifying files on disk.

- `reason`: `"undo"` or `"retry"`
- `removedTurns`, `remainingTurns`
- `replacedTurnId` (optional string): identifier of the undone or retried turn

## Terminal screen contract

1. **Startup progress (no questions):** With a model and `--dir` given, `da chat` asks nothing before the composer. Missing weights download on one status line (`Downloading Qwen4 35B-A3B  1.2GB of 19.0GB`), then load on one line (`Loading Qwen4 35B-A3B`).
2. **Working line:** While a turn or tool runs, `da chat` draws a single fixed working line starting with `── ` and containing `Working`. While processing the prompt before the first token arrives it shows `── ⠋ Working · reading · 3s ──`; once tokens stream it shows the turn's live token count (`── ⠋ Working · 12s · 412 tokens ──` or `── ⠋ Working · 12s · 1.4k tokens ──`), plus `1 queued` when a follow-up message is waiting. It clears the line before any approval prompt, before streaming output, and when the turn ends.
3. **Single-key approvals:** Every tool approval starts with `? ` at column 0 (`? Edit notes.md (+1 -1 lines)` or `? Fetch https://example.com`) and accepts one keypress on a TTY with no Enter required (`y` once, `a` always for this session unless locked, `p` always in this project, `w` always allow web browsing, `d` full diff when truncated, `n` / `Esc` / `Enter` / `Ctrl-C` no).
4. **Narrow status line:** The composer status bar stays on one line even at ~50 columns, dropping right-hand hints first, then `web`, then the working folder name before dropping the model name or context count.
5. **Typing while working:** Pressing bare `Esc` (or `Ctrl-C`) stops the running turn immediately and keeps partial output produced so far. Typing a message and pressing Enter while a turn runs queues it, marks it as queued on screen, and sends it automatically when the current turn ends.

## Live status file

Every running `da chat` process writes an atomic JSON status snapshot at:

```text
~/.cache/desert-ant/status/<pid>.json
```

When `DESERTANT_CACHE` is set, `status` moves under `<DESERTANT_CACHE>/status`. Files are written with `0600` permissions, throttled to ~4Hz during streaming, updated immediately on state transitions and setting changes, and removed on clean exit (`SIGHUP`/`SIGTERM` included).

Key fields in schema version `1`:

- **Process and session:** `schema`, `pid`, `sessionId`, `transcript`, `dir`, `name`, `server` (`"local"` or shared server URL), `workspaceKind` (`"writing"`, `"code"`, `"mixed"`)
- **Live activity:** `state` (`idle`, `downloading`, `waiting_for_server`, `loading_model`, `reading_prompt`, `reading_results`, `thinking`, `responding`, `running_tool`, `compacting`, `awaiting_approval`, `error`), `working`, `label`, `detail`, `progress`, `tokens`, `turnStartedAt`, `phaseStartedAt`, `lastProgressAt`, `updatedAt`, `queued`, `tool`, `prompt` (with `options` and untruncated `diff`), `notice`
- **Check:** `checkEnabled` says if the check after answers is on. `check` is `{ turnId, files, phase }` while a check runs (`"running"`) or a correction waits for an empty input line (`"waiting"`), and is absent otherwise. `state` stays `idle`, because the person can type; a new message stops the check.
- **Model and context:** `model`, `displayName`, `edition`, `contextUsed`, `contextWindow`, `maxContextWindow`, `contextMode` (`"auto"`, `"32k"`, `"64k"`, `"128k"`, `"256k"`, `"1m"`, `"max"`), `contextNote`
- **Live session settings:** `mode` (`"ask"`, `"plan"`, `"auto-edit"`), `webEnabled`, `webAlwaysAllow`, `toolsEnabled`, `maxTokens` (`null` means auto/uncapped), `temperature`, `autoEdit`, `autoEditScope` (`"off"`, `"session"`, `"project"`), `projectAllowCount`, `projectAllowRules` (display rules such as `"edit:docs/*.md"`, `"git:stage"`, `"run:swift test"`, `"web:docs.swift.org"`), `protectedPaths`, `skills`

## Shared model server

When `da serve` runs (on loopback, LAN, or Tailscale), it writes `~/.cache/desert-ant/servers/<pid>.json` with its advertised URL and direct local address, and removes the file on shutdown.

- `da chat --server <url>` connects explicitly to that server.
- Without `--server` (and without `--no-server`), `da chat` probes running `da serve` instances on this machine and attaches automatically when the server already holds the requested model (or when no model was named), so multiple terminal chats share one model copy in memory.
- When no server is running and the chat has a working folder, `da chat` starts a server of its own on a free loopback port. That server isn't listed in `servers/`, and it stops when the chat ends. Pass `--no-server` to load the model inside `da chat`.
- All tools, workspace edits, approvals, and JSONL transcript writes still run locally in `da chat`.

## Model download progress

Every language model weight download (`da pull`, `/model` in chat, `da serve`, and Web Chat) writes atomic JSON progress files at:

```text
~/.cache/desert-ant/downloads/<id>-<edition>.json
```

When `DESERTANT_CACHE` is set, `sessions`, `servers`, and `downloads` all move under `<DESERTANT_CACHE>`. `da doctor --json` reports the active directory in `downloadsDir`.

```json
{"completedBytes":1234567890,"displayName":"Qwen3.5 4B","edition":"silver","model":"qwen3.5-4b","pid":4242,"startedAt":"2026-12-21T20:10:00Z","state":"downloading","totalBytes":2300000000,"updatedAt":"2026-12-21T20:11:30Z"}
```

- `state` is `downloading`, `verifying`, `done`, `failed` (with `"error"`), or `cancelled`.
- Progress writes are throttled to at most once every 500ms; state transitions write immediately.
- Terminal state files stay on disk until the next download of that model and edition replaces them. A `downloading` file whose `pid` has exited means the process crashed.
- Downloads are serialized per model and edition across processes: a second `da pull` or `/model` waits for the active download and exits with its result instead of downloading twice.
- Sending `SIGTERM` to `pid` writes `"state": "cancelled"` and stops the download cleanly.
