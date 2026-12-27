# Writing, targeted editing, locks, and AGENTS.md

Connect a single working folder to `da chat`, `da run`, or `da serve` to read, edit, lock, and version drafts, notes, and source files on your machine without giving the model access to the rest of your disk.

```sh
da serve qwen3.5-4b --dir ~/DesertAnt
da chat qwen3.5-4b --dir ~/Notes
da chat qwen3.5-4b --dir ./docs --read-only
```

`da init` can save a default working folder (default `~/DesertAnt` on macOS and Linux, `%USERPROFILE%\DesertAnt` on Windows) in `~/.config/desertant/workspace.json`. Pass `--dir <folder>` to pick a different folder for one session, `--read-only` to disable writes, or `--no-dir` to run without a folder.

## How the single-folder jail works

Every read, search, edit, and write stays strictly inside the granted folder:

- **No escaping upward:** Every path resolves symlinks (including chains of dangling symlinks) before touching disk. Relative paths like `../` and symlinks pointing outside the granted folder are blocked.
- **No writable home folder:** `~`, parent directories above `~` (such as `/Users` or `/`), and filesystem roots cannot be mounted writable. Pick a subfolder such as `~/DesertAnt`, or connect read-only.
- **Hidden files and secrets blocked:** Dotfiles and hidden folders (`.git`, `.ssh`, `.aws`, `.config`, `.vscode`, `.env`, `.env.*`, `.envrc`) and credential/key files (`.pem`, `.key`, `.p12`, `.pfx`, `.p8`, `id_rsa*`, `id_ed25519*`, `credentials*`, `secrets.*`) are blocked on both reads and writes.
- **No silent overwrites:** Every edit and write shows a line-numbered diff preview and waits for approval before changing a byte.

## Outline-first reading and targeted edits

Local language models work faster and stay sharper when they read only what they need instead of stuffing whole files into context. The workspace tools are built around that:

- **`workspace_list_files`:** Lists up to 250 files by default in the folder (or a subfolder) up to 12 levels deep, skipping build artifacts and hidden folders.
- **`workspace_read_file`:** Reads a whole file, an `outline: true` view (Markdown headings with line ranges, word counts, and estimated reading time, or code declarations with line numbers), or a line slice (`offset` and `limit`).
- **`workspace_search_files`:** Searches across the folder or inside a single `path`, with optional surrounding `context` lines.
- **`workspace_edit_file`:** Applies targeted changes to an existing file in three ways:
  - Exact or whitespace-normalized unique `old_text` / `new_text` replacement.
  - Line-range replacement (`start_line` / `end_line`) with optional `anchor` verification.
  - Atomic multi-hunk `edits` arrays in one diff preview and one approval step.
- **`workspace_write_file`:** Creates a new file or replaces a full file when explicitly needed.
- **`workspace_git`:** Inspects status, diffs, logs, branches, blame, and approval-gated staging or local commits.
- **`workspace_run`:** Runs build, test, or lint commands inside the working folder with process-group timeouts, child environment secret stripping, and `run:<prefix>` project allowlist rules. High-risk binaries, shell pipelines, and arbitrary command wrappers always require one-time confirmation.

Before an approved edit writes to disk, desertant checks that the file was not modified externally while you were reviewing the diff. If it changed, the apply is aborted and nothing is overwritten.

## Ant Stride

`da chat` runs its tools with Ant Stride, a precompiled part of the release that decides what happens between the steps of a task:

- **Long tasks:** When the conversation gets too long for the context window, the model first writes down what's left to do and which rules apply. Older results then make room, and the model goes on with your messages, the files it changed, and those notes.
- **Loops:** A model that repeats a step is told so, and after the third time it only sees the last result. A model that keeps reading without getting further is stopped.
- **Large output:** The model sees up to 22,000 characters of a command's output, and the numbers of the lines that were left out. A list of a large folder ends with the number of files in each subfolder.
- **The check:** After an answer that changed files, the model checks its work in a private copy of the folder. On data-analysis tasks that answer with numbers from workspace files, Ant Stride also runs a read-only Python check against the raw data before finishing. When something was wrong, `da` corrects the files or tells you what it isn't sure about. The first answer stays on screen while the check runs. On Windows, the check runs before the turn ends. The check stops when you start typing a new message, so the model is ready for it. Small models, Plan mode, and turns with commands that may have changed something outside the folder have no check. Pass `--no-check` to turn it off, or type `/check off` in the chat.

Ant Stride opens no files and no connections. The open-source CLI does the reading, the editing, and the asking, so every permission, lock, and backup on this page applies. A CLI you build from source works without it.

## Desert Ant Scout

[Desert Ant Scout](models/ant-scout.md) (`ant-scout`, 1.1GB) is a 2B companion model trained for 32 languages that runs in-process alongside your main model during folder tasks in `da chat --dir` and `da run --dir` with no separate server or port:

- **Lazy load and automatic unload:** Scout stays unloaded until a folder session hits a large tool output, a mismatched edit anchor, or a verification check. Short turns pay zero extra memory or startup time. When you set up a working folder in `da init`, `da init` downloads `ant-scout` once if your machine has headroom; otherwise `da chat --dir` downloads weights once in the background when the session starts (skipping offline and CI environments, or disks with under 2GB free) and prints a one-line notice. One-shot `da run --dir` uses cached weights immediately without starting a background download. Scout releases its weights from memory after 10 minutes of idle time and unloads when the session exits.
- **Memory-aware context sizing:** After reserving OS headroom and the main model's memory and KV cache, Scout runs at 32K context with at least 5GB of free headroom and 16K with 2.8-5GB of headroom. On discrete GPUs whose VRAM is filled by the main model, Scout falls back to host CPU RAM automatically when at least 12GB of RAM is available (24GB for 32K). On smaller machines, Scout stays off.
- **What Scout handles:** Condensing large command and search outputs to the exact lines and paths relevant to your request (saving the raw output as an expandable artifact), recovering exact anchors when a file edit misses whitespace or context, and running independent post-reply checks in `da chat --dir`.
- **Controls:** Download weights ahead of time with `da pull scout`. Turn Scout off for one run with `--no-scout` or globally with `DESERTANT_NO_SCOUT=1`, or toggle and inspect it inside chat with `/scout`, `/scout on`, and `/scout off`. Set `DESERTANT_SCOUT_PATH` to point at a local `.antk` file or directory, or set `DESERTANT_HELPER_URL` and `DESERTANT_CRITIC_URL` to route calls to a shared server instead.

## Native PDF and Office documents

Inside a working folder, `da chat`, `da run`, and `da serve` inspect and edit PDF, Word (`.docx`), Excel (`.xlsx`), PowerPoint (`.pptx`), and OpenDocument (`.odt`, `.ods`) files directly through `workspace_edit_document` without corrupting formatting, shared formulas, charts, comments, tracked changes, or AcroForm fields. Every document edit follows the same folder jail, diff summary, approval prompt, and on-disk backup snapshot rules as text and code files.

## Modes, `@` mentions, protected paths, and slash skills

- **Modes (`Ask` / `Plan` / `Auto-edit`):** Press `Shift+Tab` (or run `/mode` / `/plan`, or click the composer mode pill in Web Chat) to switch between **Ask** (confirm each edit), **Plan** (read-only planning with mutating tools omitted), and **Auto-edit** (apply edits to unlocked, unprotected files without asking).
- **`@file` and `@file#Heading` mentions:** Type `@` in `da chat` or Web Chat to autocomplete workspace files and Markdown headings. Referenced slices are attached cleanly inside `<attached_file>` fences on that turn.
- **Protected paths warn list:** Built-in sensitive workspace files (`AGENTS.md`, `CLAUDE.md`, `.desertant/**`, `.github/workflows/**`, package manifests and lockfiles, `Dockerfile*`, `Makefile`, `*.entitlements`, `.obsidian/**`, at root or in subfolders) always ask for one-time confirmation, even in Auto-edit mode. Add your own patterns with `/protect <pattern>` (such as `/protect chapters/final/**` or `/protect pricing.md`), via Web Chat Settings, or with the one-click shield toggle in the Files pane.
- **Reusable slash skills:** Built-in writing and coding actions (`/proofread`, `/tighten`, `/outline`, `/summarize`, `/review`, `/explain`) work out of the box. Add custom Markdown skills in `<workspace>/.desertant/commands/` or `~/.config/desertant/commands/`, or create them with `/skills new` or the custom skill form in Web Chat Settings.

## Approvals, auto-edit, and project allowlists

- **In `da chat`:** Each edit prints a word-wrapped diff preview and asks: `y` approves that change once, `a` approves edits to that file for the rest of the session, `p` adds that file to the project allowlist, `d` prints the full diff, and Enter or `n` declines.
- **Auto-edit mode:** New writable folder sessions start in auto-edit mode by default (pass `--ask` to start in Ask mode, or use `/auto-edit off` / `/auto-edit save` inside chat). Auto-edit applies unlocked file edits and safe build or test commands in the working folder without asking. Protected paths, locked lines, destructive Git actions (`commit`, `checkout`, `discard`, `stash`), and unsafe shell commands still ask, and every edit saves a backup snapshot (`/revert` or `/history`).
- **Unattended mode (`--allow-all` / `--yolo`):** For headless automation, CI, or sandboxed coding evaluations with no terminal, pass `--allow-all` (alias `--yolo`) to `da run` or `da chat`. Every file edit, Git action, shell command, and enabled web request runs without prompting. This flag is never saved to `permissions.json` and cannot be combined with `--read-only`. Combine with `--max-rounds <n>` (defaults to `0`, unlimited) and `--command-timeout <seconds>` (1 to 600s, default 45s) to control long agent runs.
- **Project allowlist:** Run `/allow <pattern>` inside `da chat` (or pass `--allow <pattern>` on the command line) to pre-approve specific file globs (`docs/*.md`, `src/**`, `README.md`), safe command prefixes and argument wildcards (`run:swift test *`, `run:pytest *`, `run:cat *`, `run:read-only`), safe Git staging (`git:stage`, `git:unstage`), or public web hosts (`web:docs.swift.org`, `web:*.github.com`). Compound read-only inspection commands staying inside the working folder run without prompting; outside-folder read-only commands prompt once with `run:read-only` session and project approval options. Rules are saved outside your folder in the workspace state directory (`permissions.json`, `0600`) so Git stays clean and untrusted repos cannot grant themselves permissions. Run `/allow` to inspect rules, `/allow rm <n>` to remove one, or `/allow clear` to reset.
- **In `da serve` (Web Chat):** Direct tool writes remain blocked (`403`). Proposed edits stage into a plan and open in the split-pane Document and Diff Canvas with inline word-level highlights. Click **Apply**, **Allow `<file>`**, **Allow in project**, or **Decline**. Open **Settings** to toggle **Auto-edit files** (with warning) or edit the **Project allowlist**.

## Protected line and paragraph locks

Lock headlines, opening paragraphs, quotes, or code blocks that you want the assistant to leave untouched.

### In Web Chat

- In **Preview** view, hover any heading or paragraph and click the lock icon on the left.
- In **Source** view, click a line number to lock that line, or Shift+click a second line number to lock the full range.
- Click a locked indicator again to unlock it.

### In `da chat`

```text
/lock draft.md 1-5                Lock lines 1 through 5
/lock draft.md "Opening"          Lock an entire Markdown section by heading
/locks                            List all active locks in the workspace
/locks draft.md                   List locks for one file
/unlock draft.md 1-5              Unlock a range
/unlock draft.md all              Remove all locks on draft.md
```

### Inline lock markers

You can also lock ranges right inside any Markdown or source file so the lock travels with the file in git or Obsidian:

```markdown
<!-- da:lock -->
This headline and opening stay exact.
<!-- da:unlock -->
```

For code files, use `// da:lock` / `// da:unlock` or `# da:lock` / `# da:unlock` (single-line comments lock that line, or pair `da:lock` and `da:unlock` to lock a block).

### How locks behave

- Locks anchor to the verbatim locked passage (`lockedText`) rather than fixed line numbers. The model can add, remove, or rewrite lines above or below a locked passage, and the lock tracks the passage to its new line range automatically.
- Active locks are injected into the system prompt on every turn so the model knows which passages are off-limits before writing an edit.
- If a model proposes an edit that modifies or deletes locked text, approval is **forced** with a locked-text warning, even when Auto-edit is on or you previously allowed edits to that file.

## Durable backups, diffs, and restore

Before any approved model edit or direct inline save in Web Chat modifies a file, desertant writes an immutable backup snapshot (`.before` and `.after` bytes plus metadata) outside your working folder so `git status`, static site generators, and Obsidian vaults stay clean:

- **macOS:** `~/Library/Application Support/desertant/workspaces/<folder>-<hash>/`
- **Linux:** `$XDG_STATE_HOME/desertant/workspaces/<folder>-<hash>/` (default `~/.local/state/desertant/workspaces/...`)
- **Windows:** `%LOCALAPPDATA%\desertant\workspaces\<folder>-<hash>\`

Snapshots survive restarts and browser reloads.

### In `da chat`

```text
/diff                 Show the latest applied diff
/history              List recent snapshots across the folder
/history draft.md     List snapshots for one file
/undo                 Undo the last turn and restore files da wrote in it
/revert               Undo the latest applied edit (verifies file has not diverged)
/restore <id>         Restore any older snapshot (saves a safety backup of current file first)
```

### In Web Chat

Open the **History** tab in the split-pane canvas to browse every saved snapshot for the active file, inspect its timestamp and line delta, and click **Restore** to roll back non-destructively (a safety snapshot of your current text is saved first).

## Workspace `AGENTS.md` instructions

Place an `AGENTS.md` (or `agents.md`) file at the root of your working folder with your voice rules, audience, formatting habits, or project build commands. `da chat`, `da run`, and `da serve` load it automatically into the system prompt on every turn (capped at 12KB so small-context models keep room for your documents).

Three starter templates are built in:

- **`writing`:** Writing and voice rules, targeted editing habits, and audience notes.
- **`notes`:** Research note conventions, YAML frontmatter preservation, and fact/question separation.
- **`code`:** Codebase conventions, outline-first reading, and build/test commands.

Create or edit `AGENTS.md` from either interface:

- **In `da chat`:** Run `/agents` to inspect the active file, `/agents init [writing|notes|code]` to create one from a template, or `/agents edit` to open it in `$EDITOR`.
- **In Web Chat:** Click `+ AGENTS.md` in the split-pane header to pick a template, then edit and save (`Cmd+S` / `Ctrl+S`) inline.
