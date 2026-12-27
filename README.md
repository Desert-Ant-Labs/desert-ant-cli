<img src="docs/banner.png" width="1280" alt="Desert Ant CLI: Little brains on your machine. Serves Qwen3.5 4B locally with offline Web Chat and folder editing, and pipes Voz transcription into Redact.">

# Desert Ant CLI

![Swift](https://img.shields.io/badge/Swift-macOS%20%7C%20Linux%20%7C%20Windows-F05138?logo=swift&logoColor=white) ![Release](https://img.shields.io/github/v/release/Desert-Ant-Labs/desert-ant-cli?color=ADB49C&label=release) ![License](https://img.shields.io/badge/license-Source--Available-ADB49C)

Run open-weight language models and specialized models for audio, text, and vision from the terminal with [Desert Ant Labs](https://desertant.com). Weights download once, and nothing leaves the device. `da` is short for `desertant`.

Install on macOS or Linux:

```sh
curl -fsSL https://desertant.com/install.sh | sh
```

On Windows, from PowerShell:

```powershell
irm https://desertant.com/install.ps1 | iex
```

To install with Homebrew, mise, or Scoop, or for Linux and Windows system requirements, see [Install](#install).

Start with `da init` (launched automatically after running the install script, or on your first interactive `da`) to detect your hardware, pick a model that fits your machine, open the local web chat and Benchmark view, chat in your terminal, connect coding agents, or copy SDK snippets:

```console
$ da init
```

Open the offline web chat and Benchmark view in your browser, or chat directly in your terminal (each opens the model picker, or pass a model and folder like `da serve qwen3.5-4b --dir ~/Notes`):

```console
$ da serve
$ da chat
$ da bench --ui
```

## Gallery

<table>
  <tr>
    <td width="50%">
      <img src="docs/screenshots/web-chat-editing-light.png" alt="Offline Web Chat split-pane editing canvas in light mode with word-level diff review, AGENTS.md, and one-click Apply or Decline">
      <br><sub><b>Targeted Editing &amp; Diff Canvas (Light)</b> · split-pane diff review, locked lines, automatic backups, and <code>AGENTS.md</code></sub>
    </td>
    <td width="50%">
      <img src="docs/screenshots/web-chat-editing-dark.png" alt="Offline Web Chat split-pane Markdown Preview in dark mode with YAML frontmatter, locked headline, and per-URL Web approval">
      <br><sub><b>Markdown Preview &amp; Opt-In Web (Dark)</b> · YAML frontmatter, paragraph locks, and per-URL web fetch approval</sub>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="docs/screenshots/web-chat-light.png" alt="Desert Ant web chat in light mode with local specialist tool calls, tables, and floating glass composer">
      <br><sub><b>Offline Web Chat (Light)</b> · floating glass UI, local Redact and Title tools, and a single working folder</sub>
    </td>
    <td width="50%">
      <img src="docs/screenshots/web-chat-dark.png" alt="Desert Ant web chat in dark mode with syntax-highlighted Swift code blocks and Markdown tables">
      <br><sub><b>Offline Web Chat (Dark)</b> · syntax-highlighted code blocks, tables, collapsible toolbar, and Share Cards</sub>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="docs/screenshots/terminal-chat.png" alt="Interactive terminal chat with tool calls, aligned tables, and border-free Swift code blocks">
      <br><sub><b>Terminal Chat</b> · streaming Markdown, aligned tables, border-free code blocks, and <code>/copy code</code></sub>
    </td>
    <td width="50%">
      <img src="docs/screenshots/terminal-serve.png" alt="da serve startup panel and live SSE request log">
      <br><sub><b>Local API Server</b> · OpenAI, Anthropic, specialist routes, Tailscale, and live request log</sub>
    </td>
  </tr>
  <tr>
    <td colspan="2">
      <img src="docs/screenshots/benchmark-scorecard.png" alt="Interactive Benchmark Scorecard comparing local models with exportable PNG card">
      <br><sub><b>Benchmark Scorecard</b> · sweep local models and export high-DPI Hardware Scorecard PNGs</sub>
    </td>
  </tr>
</table>

Or run any specialized model directly. [Transcribe](#transcripts-and-captions) a recording, with a time on each line:

```console
$ da voz talk.mp4 -t
0:00  We build small models that run on the device.
0:04  Nothing leaves the phone, and there is no cloud bill.
Transcribed 48 minutes of audio in 9.7s, 296x realtime.
```

[Cut the best moments](#captioned-clips) into clips, with the captions burned in:

```console
$ da clips talk.mp4 --captions burn
 1  10:14 to 10:42  27s
    The one thing the meter can't sell you is inference that costs nothing.
    talk_clip-1.mp4
8 clips from 48 minutes in 41s.
```

[Score a photo](#photos) for sharpness and looks, and tag what is in it:

```console
$ da eye IMG_0056.jpeg
photo  keeper 0.27  aesthetic 0.76  cover 0.73  sharpness 0.89
sharp, cat, animal, keeper, pet, couch, furniture, himalayan
2 pets
```

[Redact](#models) names, emails, and phone numbers in a text:

```console
$ da redact "Email Anna at anna@example.hu or call 555-0100"
Email [GIVEN_NAME_1] at [EMAIL_1] or call [PHONE_1]
```

[Run several models](#flows) on a file in one command. This flow cleans up the sound, transcribes it, and cuts the best moment into a captioned clip:

```console
$ da flow run podcast-clips episode.mp4
episode_clear_clip-1.mp4

Ran 5 steps in 2.6s.
```

## Install

desertant runs on Apple silicon Macs with macOS 14 or later, on Linux on x86_64 and arm64, and on Windows 10 and 11 on x64. Install it with the script, Homebrew, or mise:

```sh
curl -fsSL https://desertant.com/install.sh | sh
```

The installer walks straight into `da init` in interactive terminals so you can pick a model and start chatting or benchmarking right away. Pass `DESERTANT_NO_INIT=1` in CI or scripts to skip setup.

```sh
brew install desert-ant-labs/tap/desertant
```

```sh
mise use -g "ubi:Desert-Ant-Labs/desert-ant-cli[extract_all=true]"
```

On Windows, install it from PowerShell. desertant needs the Microsoft Visual C++ Redistributable, which the script checks for:

```powershell
irm https://desertant.com/install.ps1 | iex
```

Or install it with Scoop. For the redistributable, Scoop suggests `extras/vcredist2022`, after `scoop bucket add extras`:

```powershell
scoop bucket add desert-ant https://github.com/Desert-Ant-Labs/scoop-bucket
scoop install desertant
```

Update with `da update`, `brew upgrade desertant`, `mise upgrade`, or `scoop update desertant`. After installing, run `da init` to pick a model for your machine, start chatting, benchmark your hardware, or copy SDK setup snippets.

On Linux, desertant needs glibc 2.35 or later, such as Ubuntu 22.04, Debian 12, or Fedora 41, and libcurl. ffmpeg reads compressed audio, video, and images, and libheif reads HEIC photos:

```sh
sudo apt install ffmpeg libheif-examples libheif-plugin-libde265
```

On Windows, ffmpeg reads compressed audio, video, and images:

```powershell
winget install Gyan.FFmpeg
```

### Uninstall

Remove the CLI, saved settings, chat history, and downloaded models with `da uninstall`:

```sh
da uninstall
da uninstall --keep-cache   # keep downloaded models for other Desert Ant apps
```

If you installed with Homebrew, run `da uninstall` to clear local settings and cached models, then remove the formula with `brew uninstall desertant`. With Scoop, run `da uninstall`, then `scoop uninstall desertant`. `da uninstall` never deletes your files in `~/DesertAnt`.

## API key

You only need an API key when you use our models in production. Create a free API key and save the key:

```sh
desertant auth login
```

In CI or a pipeline, set `DAL_API_KEY` instead.

## Coding agents

`desertant skills` adds desertant's instructions to the coding agents you have installed, in the current project. Claude Code and Pi get a skill file, and Codex gets a section in `AGENTS.md`. Add `--mcp` to register the local `da mcp` server in `.mcp.json` (or `~/.claude.json` with `--global`).

```sh
da skills
da skills --mcp
```

`da mcp` runs a local Model Context Protocol server over stdio so Claude Code, Pi, Cursor, and Codex can call every local specialist model (`desertant_voz`, `desertant_redact`, `desertant_emo`, `desertant_eye`, and the rest), local language models (`desertant_llm`, `desertant_models`), offline doc resources (`desertant://docs/<page>`), and workflow prompts without cloud API keys. Pass `--tools voz,redact --no-llm` to expose a focused tool set, or `--workspace <dir> --read-only --no-download` to confine file access and block on-demand downloads.

To connect a coding agent directly to a local language model server:

```sh
# Pi coding agent (extension and skill package)
pi install npm:@desert-ant-labs/pi-desertant
pi --provider desert-ant --model qwen4-35b-a3b

# Or write the desert-ant provider directly to ~/.pi/agent/models.json
da serve qwen4-35b-a3b --configure-pi

# Goose coding agent (writes desert-ant.json to Goose custom_providers)
da serve qwen4-35b-a3b --configure-goose
GOOSE_PROVIDER=desert-ant GOOSE_MODEL=qwen4-35b-a3b goose session

# Claude Code (Anthropic Messages API)
ANTHROPIC_BASE_URL=http://127.0.0.1:11437 ANTHROPIC_API_KEY=local claude

# OpenAI-compatible SDKs (Chat Completions)
OPENAI_BASE_URL=http://127.0.0.1:11437/v1 OPENAI_API_KEY=local
```

`desertant skills claude` sets up Claude Code alone, and `--global` sets up the agent for all your projects. To have an agent install desertant and set itself up, paste this into it:

```text
Install the Desert Ant CLI with: curl -fsSL https://desertant.com/install.sh | sh
Then run `desertant skills --mcp` in this project.
```

An agent with a shell can also use desertant without setup: every command returns JSON with `--json`, reads stdin, and exits 0, 1, or 64, and `da schema --json` describes each command and how they chain.

## Language models

desertant runs nine curated open-weight models on device with Metal, CUDA, Vulkan, and CPU kernels: `qwen4-35b-a3b`, `muse-glimmer-1.5`, `diffusion-gemma-26b`, `inkling-2-mini`, `qwen3.5-9b`, `gemma-4-e4b`, `qwen3.5-4b`, `ministral-3-3b`, and `gemma-4-e2b`, plus the 1.1GB `ant-scout` companion model for folder chats. `chat`, `run`, `serve`, `bench`, `pull`, `info`, and `code` use Desert Ant Silver, the edition tuned for local speed and smaller memory footprints. Pass `--standard`, `--edition standard`, or a `:standard` suffix for the Standard 4-bit edition. On Linux with an NVIDIA driver, the install script adds the CUDA library beside the binary; `desertant doctor` shows whether it loaded. [docs/llm.md](docs/llm.md) lists all models and backends.

Pass a local `.antk` file or folder directly to `da chat`, `da run`, `da serve`, or `da bench`, or set `DAL_LLM_DIR` to a folder of local weights:

```sh
da chat qwen3.5-4b
da chat /path/to/model.antk
da run gemma-4-e4b "Summarize these release notes" -f CHANGELOG.md
da run qwen3.5-4b "Return name and date as JSON" --json-schema schema.json
```

### Interactive chat

`da chat` renders word-wrapped streaming Markdown in the terminal with aligned tables, border-free code blocks that copy cleanly, clickable links, a framed composer with live `/` command autocomplete and status bar, persistent input history, and `Ctrl-C` cancellation that stops only the current reply. Pass `--continue` to resume the last saved session, or run `/sessions` to pick one.

Pass `--tools` (or run `/tools` inside chat) to let the local language model call Desert Ant specialist models on device during a conversation, such as transcribing a recording with Voz and redacting personal data with Redact in one turn. If you choose a working folder during `da init` (default `~/DesertAnt` on macOS and Linux, `%USERPROFILE%\DesertAnt` on Windows) or pass `--dir <folder>`, chat also gets strictly scoped tools inside that one folder (`workspace_list_files`, `workspace_read_file` with optional outline and line ranges, `workspace_search_files`, `workspace_edit_file`, `workspace_write_file`, `workspace_git`, and sandboxed `workspace_run` with symlinks jailed and secret files such as `.env` and private keys blocked). Every edit and write saves an automatic backup snapshot on disk before changing a file, shows a line-numbered diff preview, and asks for approval (`y` once, `a` for that file for the session, `p` to save a project rule, `d` for the full diff, anything else declines). Switch between **Ask**, **Plan** (read-only), and **Auto-edit** with `Shift+Tab` or `/mode`, mention files or Markdown sections with `@file` or `@file#Heading`, protect sensitive files or folders with `/protect`, and lock headlines, paragraphs, or line ranges with `/lock` (or click a paragraph in Web Chat) so the model cannot edit them without stopping to ask you explicitly. Pass `--read-only` to disallow writes, or `--no-dir` to disable the saved folder for one session.

In a working folder, `da chat --dir` runs Ant Stride to keep long tasks going past the context window, edit PDF, Word, Excel, PowerPoint, and OpenDocument files natively, and check changed files and numerical answers against your request after the reply. On machines with enough free memory, `da chat --dir` and `da run --dir` load [Desert Ant Scout](docs/models/ant-scout.md) (`ant-scout`, 1.1GB) in-process on demand to condense large tool outputs, recover mismatched file edits, and run independent post-reply checks without starting a second server. Pass `--no-check` to turn off the check, `--no-scout` to turn off Desert Ant Scout, or toggle either inside chat with `/check` and `/scout`. [docs/editing.md](docs/editing.md#ant-stride) covers how both work.

### Folder agent benchmarks

Measured pass rates on folder-editing, multilingual document, and code benchmarks at 128K and 32K context windows:

| Task suite | Model (Standard 4-bit) | Bare model | Goose | Ant Stride + Desert Ant Scout |
| :--- | :--- | :---: | :---: | :---: |
| Multilingual Public Docs (60 tasks, 128K) | Muse Glimmer 1.5 | 55/60 (91.7%) | 49/60 (81.7%) | **57/60 (95.0%)** |
| Multilingual Public Docs (60 tasks, 32K) | Muse Glimmer 1.5 | 52/60 (86.7%) | 53/60 (88.3%) | **59/60 (98.3%)** |
| Multilingual Public Docs (60 tasks, 128K) | Qwen4 35B-A3B | 41/60 (68.3%) | 47/60 (78.3%) | **55/60 (91.7%)** |
| Multilingual Public Docs (60 tasks, 128K) | Inkling-2-Mini | 40/60 (66.7%) | 36/60 (60.0%) | **57/60 (95.0%)** |
| SWE-bench Verified (N=23, 128K) | Muse Glimmer 1.5 | 17/23 (73.9%) | 16/23 (69.6%) | **19/23 (82.6%)** |

<sub>All local models ran in Standard 4-bit with plain decoding on identical workspaces and graders; Desert Ant Scout adds a 1.1GB 2B companion model. On the same 60-task Multilingual Public Docs suite with web tools disabled, Claude Sonnet 5.6 scored 51/60 (85.0%) and Claude Haiku 5.5 scored 50/60 (83.3%). SWE-bench Verified uses the 23-task multi-repo subset from our local harness suite.</sub>

Pass `--web` (or run `/web` inside chat) to let the model search the web (`web_search`) and read public web pages (`web_fetch`). Free search works right away with no account via Tavily. Chat asks before every request: `y` allows it once, `a` allows web search or that site for the rest of the session, and anything else declines. With no terminal to ask on, such as when input is piped, every request is declined. Nothing sends cookies or runs JavaScript, and `web_fetch` refuses this machine and the local network, including redirects that point there.

### Web search and reading web pages

Web access is **off by default** in both terminal chat and Web Chat so nothing leaves your machine unless you turn it on.

1. **Turn it on:** Pass `--web` to `da chat` or `da run`, type `/web` inside chat, or click **Web** in the Web Chat composer bar.
2. **Start searching right away:** Web search works immediately with no account or API key under a fair-use limit. Every search query and webpage link asks for your permission first.
3. **Optional free upgrade (1,000 searches/month, no credit card):** Sign in once with Tavily so you do not hit the shared limit:

```sh
da web login          # opens your browser, connects automatically (no copy-paste)
da web status         # check whether you are using free search or a Tavily account
da web key            # paste an API key instead (or set TAVILY_API_KEY)
da web logout         # disconnect and return to free search without an account
```

Inside `da chat` you can also run `/web login`, `/web key`, `/web status`, and `/web logout`. In Web Chat, open **Settings** and click **Sign in with Tavily** (or expand **Use an API key instead**). See [docs/serve.md](docs/serve.md) for full details and safety rules.

Inside chat, slash commands control the session without restarting: `/model`, `/edition [silver|standard]`, `/context [auto|32k|128k|1m|max|<n>]`, `/compact [focus]`, `/mode [ask|plan|auto-edit]`, `/plan`, `/skills [list|new|rm]`, `/proofread`, `/tighten`, `/outline`, `/summarize`, `/review`, `/explain`, `/tools`, `/web [on|off|always|ask|status|login|key|logout]`, `/check [on|off]`, `/scout [on|off|status]`, `/auto-edit [on|off|save]`, `/allow [list|<pattern>|rm|clear]`, `/protect [list|<pattern>|rm|clear]`, `/dir [path|off]`, `/git [status|diff|log|branch]`, `/agents [init|edit]`, `/diff`, `/history [file]`, `/revert [id]`, `/restore <id>`, `/lock <file> <lines|heading>`, `/unlock <file> [lines|all]`, `/locks [file]`, `/cron`, `/file <path>`, `/code [lang]`, `/sessions`, `/rename <title>`, `/copy [code]`, `/retry`, `/undo`, `/system`, `/temp`, `/max-tokens`, `/think`, `/stats`, `/bench`, `/save`, `/new`, and `/clear`.

### Writing, targeted editing, locks, and `AGENTS.md`

When you connect a single working folder (`--dir <folder>` or saved during `da init`), both `da chat` and `da serve` turn into a local writing and editing workspace built for small-context models and data safety:

- **Outline-first targeted edits:** `workspace_read_file` supports `outline: true` (Markdown headings with word counts and line ranges, or code declarations) and `offset`/`limit` line slices. `workspace_search_files` supports single-file `path` and surrounding `context` lines. `workspace_edit_file` applies exact or whitespace-normalized unique edits, line-range edits with optional content anchors, and atomic multi-hunk updates while verifying the file did not change on disk while you reviewed the diff.
- **Automatic on-disk backups and restore:** Before any approved edit or direct save writes a byte, desertant stores immutable `.before` and `.after` snapshots outside your folder (so `git status` and Obsidian vaults stay clean). Snapshots survive restarts and browser reloads. Inspect them with `/history` or the Web Chat **History** tab, undo the latest file edit with `/revert`, undo the last turn and restore every file `da` wrote with its file tools or background corrections in that turn with `/undo` (files changed by shell commands are named and left untouched; `/retry` regenerates the last reply without changing files on disk), or restore any older snapshot with `/restore <id>` (which backs up your current copy first).
- **Protected passage locks:** Lock a headline, paragraph, Markdown section, or code block so an assistant cannot modify it without stopping to ask you explicitly. In Web Chat, hover any heading or paragraph in Markdown Preview and click the lock icon (or click / Shift+click line numbers in Source view). In `da chat`, run `/lock draft.md 1-5` or `/lock draft.md "Opening"`, or add inline markers (`<!-- da:lock --> ... <!-- da:unlock -->`, `// da:lock`, or `# da:lock`). Locks anchor to the verbatim text rather than fixed line numbers, so the model can freely write above or below a locked passage while edits touching the locked text always force explicit confirmation even with a session grant or Auto-edit on.
- **Workspace `AGENTS.md` instructions:** Put an `AGENTS.md` file at the root of your working folder with your voice rules, audience, forbidden cliches, or project commands. `da chat`, `da run`, and `da serve` load it automatically into the system prompt on every turn. Create one from a starter template (Writing and voice, Notes and research, or Code project) with `/agents init` in chat or click `+ AGENTS.md` in Web Chat, and edit it inline at any time.

For `diffusion-gemma-26b`, `da chat` and `da run` show a live multi-line denoising canvas on a terminal by default (pass `--no-live-canvas` to disable). Inside chat, tune diffusion settings live with `/preset fast|balanced|quality`, `/canvas 64|128|256`, `/entropy 0.10`, and `/steps 48`.

### Local server, web chat, and Tailscale

`da serve` starts an OpenAI- and Anthropic-compatible local server (`POST /v1/chat/completions`, `POST /v1/messages`, `GET /v1/models`, `GET /api/tags`, `POST /api/pull`) with tool calling, cached model auto-swap, local audio transcription (`POST /v1/audio/transcriptions`), and specialist routes (`POST /v1/specialists/<id>`).

When you start it at your desk, `da serve` opens the offline web chat in your browser. Over SSH, in CI, on a tailnet, or on Linux without a display it leaves the browser closed; `--open` opens it anyway, and `--no-open` or `DESERTANT_NO_OPEN=1` keeps it closed. `--no-ui` runs an API-only server without the browser app. If you set a working folder during `da init` (or click the folder pill in the composer), local chat can read and save notes, drafts, and transcripts inside that single folder. You can also override it per session with `--dir <folder>`, `--read-only`, or `--no-dir`:

```sh
da serve qwen3.5-4b
da serve qwen3.5-4b --dir ~/DesertAnt
da serve qwen3.5-4b --dir ./notes --read-only
da serve qwen3.5-4b --no-ui
da serve diffusion-gemma-26b
```

The web chat makes zero external network requests by default. It supports streaming Markdown, tables, code copy buttons, drag-and-drop uploads for code, text, audio, video, and images (with native vision input on vision-capable models), live tok/s and TTFT readouts, live context window switching (`Auto`, `32K`, `128K`, `1M`, `Max`), first-load model warming progress in GB, DiffusionGemma live canvas streaming, per-tool toggles, composer **Mode** switching (`Ask` / `Plan` / `Auto-edit`, `Shift+Tab`), `@file` / `@file#Heading` mention autocomplete, unified **History** (`/sessions`) shared with `da chat --resume`, an opt-in Web button for approval-gated web search (Tavily) and public page reading, reusable writing and coding slash skills (with a custom skill creator in **Settings**), `/` slash commands with live autocomplete (`/model`, `/edition`, `/context`, `/compact`, `/mode`, `/skills`, `/sessions`, `/new`, `/files`, `/git`, `/cron`, `/agents`, `/folder`, `/web`, `/tools`, `/bench`, `/max-tokens`, `/temp`, `/settings`, `/theme`, `/help`), and automatic browser tab titles.

When connected to a working folder, the resizable split-pane Document and Diff Canvas adds Markdown Preview (with YAML frontmatter, a Sections menu, and syntax-highlighted code blocks), direct inline editing, one-click paragraph locking, word-level diff review, durable snapshot History, and one-click `AGENTS.md` setup. The built-in Benchmark view compares local models across `pp512 / tg128`, Coding, Prose, and 4-Prompt presets, and Share / Record exports PNG cards or 1.0x real-time speed videos directly in the browser.

To save default `da serve` options (model, port, context, Tailscale HTTPS, or working folder), put them under `"serve"` in `~/.config/desertant/config.json`, pass `DESERTANT_*` environment variables, or pass an explicit `--env-file <path>`; see [docs/serve.md](docs/serve.md).

To reach the web chat and API from your other devices over Tailscale without exposing the server on local Wi-Fi (specialist file paths stay jailed to session uploads and any granted folder, and remote browsers cannot change the host working folder):

```sh
da serve qwen3.5-4b --tailscale        # tailnet-only HTTP on your Tailscale IP
da serve qwen3.5-4b --tailscale-https  # trusted Tailscale HTTPS via `tailscale serve` (cleans up on exit)
```

### Benchmark, SDK code, and demos

Measure prompt prefill, token generation speed, time to first token, and dirty memory on your hardware. Pass `--ui` to open the interactive Benchmark view in your browser (local multi-model scorecards and Hardware Scorecard PNG export), or use `--share` in the terminal to save a benchmark card and copy a Markdown summary:

```sh
da bench qwen3.5-4b --ui
da bench qwen3.5-4b --share
da bench --all --share
```

Print copy-pasteable Swift, Kotlin, TypeScript, Python, or cURL SDK code for any language model or specialist model (including `LLMDiffusionOptions` for DiffusionGemma), or run a guided live showcase:

`da code` prints the desert-ant-core preset for Silver, such as `.qwen35_4B`, and the `Standard` preset with `--standard`, such as `.qwen35_4BStandard`.

```sh
da code diffusion-gemma --lang swift --copy
da code qwen3.5-4b --standard
da code redact --lang js
da demo diffusion
da demo agent
```

## Models

Each model has a page on [desertant.com](https://desertant.com/models/) with its numbers, its limits, and a live demo. `da info <model>` prints the same card, and `da info /path/to/model.antk` inspects local weights on disk.

- **[Voz](https://desertant.com/models/voz/)** `da voz talk.mp4`  
  Transcribe a recording, with a time on every word, in 25 languages.
- **[Who](https://desertant.com/models/who/)** `da who talk.mp4`  
  Label who said what in a recording: each speaker's turns and time.
- **[Clips](https://desertant.com/models/clips/)** `da clips talk.mp4`  
  Cut a podcast, interview, or meeting into short clips and highlights.
- **[Clear](https://desertant.com/models/clear/)** `da clear talk.mp4`  
  Studio sound: noise and room echo out, loudness leveled.
- **[Uhm](https://desertant.com/models/uhm/)** `da uhm talk.mp4`  
  Find every "uh", "um", and "hmm", with the exact span to cut.
- **[Ear](https://desertant.com/models/ear/)** `da ear talk.mp4`  
  Name the language being spoken, from 102.
- **[Groove](https://desertant.com/models/groove/)** `da groove song.mp3`  
  Find the beats, bars, tempo, sections, and drum hits of a song.
- **[Redact](https://desertant.com/models/redact/)** `da redact "<text>"`  
  Replace names, emails, and phone numbers in a text with labels.
- **[Emo](https://desertant.com/models/emo/)** `da emo "<text>"`  
  Suggest emoji for a word or a sentence.
- **[Gist](https://desertant.com/models/gist/)** `da gist "<text>"`  
  Tag a post or article with topics, from a set of 36.
- **[Tongue](https://desertant.com/models/tongue/)** `da tongue "<text>"`  
  Name the language a short text is written in, from three words, in 84 languages.
- **[Toxic](https://desertant.com/models/toxic/)** `da toxic "<text>"`  
  Flag hate, abuse, and threats in a comment, and the group a hateful one targets.
- **[Moderator](https://desertant.com/models/moderator/)** `da moderator photo.jpg`  
  Flag nudity or sexual content before a photo is uploaded or shown.
- **[Eye](https://desertant.com/models/eye/)** `da eye photos/`  
  Find, rank, and crop photos, group near-duplicates, and pick a video's thumbnail.
- **[Face](https://desertant.com/models/face/)** `da face photos/ --people`  
  Group a photo library into people, or find every photo of one person.
- **[Title](https://desertant.com/models/title/)** `da title "<text>"`  
  Suggest a short factual title and a one- or two-sentence description for any text.

Redact, Emo, Gist, and Tongue are multilingual, and Toxic reads 35 languages. Every model above runs on Apple silicon Macs, Linux, and Windows, and `da models` lists what runs on your machine.

## Transcripts and captions

`da voz talk.mp4` prints the transcript, one sentence per line, and `-t` puts the time in front of each. Caption and text files are one flag each, written beside the input:

```sh
da voz talk.mp4 --srt          # talk.srt, captions
da voz talk.mp4 --vtt --txt    # talk.vtt and talk.txt
da voz talk.mp4 -o notes.vtt   # one file, the format from its extension
da voz talk.mp4 --format srt   # SRT on stdout, for a pipe
```

Captions are cut the way broadcasters cut them: two lines of 42 characters, no more than 7s on screen. `da docs voz` has the rest.

## Speakers

`da voz talk.mp4 --speakers` transcribes and labels each line with who said it, and `--names "Anna,Ben"` names the speakers in the order they first speak. The SRT, VTT, and text files carry the names. `da who talk.mp4` alone prints each speaker's time and turns, and `--format rttm` writes them for diarization tools. `da docs who` has the rest.

## Captioned clips

`--captions burn` draws the words into each clip, for a feed where people watch without sound:

```sh
da clips talk.mp4 --captions burn
da clips talk.mp4 --captions burn --caption-style box --caption-position top --caption-color yellow
```

Captions follow the clip's shape: one short line at a time on a vertical clip, two lines on a square or wide one, in white over a soft shadow, in a font that comes with desertant, so a clip looks the same on macOS, Linux, and Windows.

`--caption-lines` and `--caption-words` change how much text a caption holds, and `--caption-align`, `--caption-font`, `--caption-size`, and `--caption-weight` set the rest of the look. `--captions srt` writes an `.srt` beside each clip instead. Burning keeps the clip's size and frame rate at the highest quality unless you pass `--quality medium` or `low`. `da docs clips` has every option.

## Photos

`da eye` scores a photo for sharpness and looks, tags what is in it, and counts the people and pets.

```console
$ da eye IMG_0056.jpeg
photo  keeper 0.27  aesthetic 0.76  cover 0.73  sharpness 0.89
sharp, cat, animal, keeper, pet, couch, furniture, himalayan
2 pets
```

On a folder, one flag asks one question about the photos together:

```sh
da eye trip/ --has beach --not blurry         # the paths of the matches
da eye trip/ --duplicates                     # near-duplicates, the keeper first
da eye trip/ --best                           # the one photo to keep
da eye trip/ --sort aesthetic --limit 5       # the five best looking
da eye trip/ --similar-to trip/IMG_3615.HEIC  # the most alike first
```

A filter prints one path per line, so the matches can go straight to another command. To move every screenshot off the desktop:

```sh
mkdir -p ~/Desktop/Screenshots
da eye ~/Desktop --has screenshot --strict | while IFS= read -r f; do mv "$f" ~/Desktop/Screenshots/; done
```

`--strict` counts a tag at a confidence of 0.9 instead of 0.5. Use it for anything that acts without asking. To set aside the extra shots of every burst and check them before deleting:

```sh
mkdir -p trip/extras
da eye trip/ --duplicates --json | jq -r '.groups[].others[]' | while IFS= read -r f; do mv "$f" trip/extras/; done
```

`--crop` writes Eye's best crop at an aspect, and on a video, `--thumbnail` writes the frame to use as its thumbnail:

```sh
da eye trip/ --sort cover --limit 5 --crop 1:1 --output-dir covers/
da eye launch.mp4 --thumbnail
```

Each run reads the photos again, at 0.3s a photo on an M4 Max. To ask many questions of a large folder, read it once into JSON and query the file:

```sh
da eye photos/ --recursive --all-tags --json > photos.json
jq -r '.[] | select(.kind == "receipt") | .input' photos.json
```

`da docs eye` lists the tags and the rest of the flags.

## Flows

A flow runs several models on a file in one command and loads each model once.

<img src="docs/media/flow-run.gif" width="800" alt="The terminal runs da flow run podcast-clips episode.mp4, which prints the path of one captioned clip and reports 5 steps in 2.6s, then time reports 2.914s.">

`da flow run podcast-clips episode.mp4` cleans up the sound of a 27s recording, transcribes it, picks the moment worth sharing, and writes it as a clip with the captions burned in. On an M3 Ultra, with the models already loaded once, the whole flow took 2.9s. The first run on a machine downloads the models and prepares them for the Neural Engine.

desertant comes with nine ready-made flows:

| Template | What it does |
| --- | --- |
| `podcast-clips` | Cleans up the sound, then cuts the moments worth sharing into clips with captions burned in. |
| `meeting-notes` | Names each speaker, replaces personal data with placeholders, and tags the main topic. |
| `transcript-and-captions` | Transcribes a recording into text, SRT, and WebVTT. |
| `who-said-what` | Transcribes a recording and names the speaker of each line. |
| `studio-sound` | Takes the noise and echo out of a recording and levels the voice. A video keeps its picture. |
| `filler-words` | Lists each uh, um, and hmm with its time. |
| `photo-keepers` | Copies the photos worth keeping into a Keepers folder, one of each near-duplicate. |
| `find-receipts` | Copies the receipts among your photos into a Receipts folder. |
| `redact-a-document` | Replaces the personal data in a text with placeholders and prints it. |

```sh
da flow run meeting-notes standup.m4a --set who.names="Anna,Ben"
da flow run podcast-clips episode.mp4 --set clips.count=3 --set clips.style=box
da flow run photo-keepers ~/Pictures/trip            # prints the plan
da flow run photo-keepers ~/Pictures/trip --apply    # copies the keepers
```

A flow saves its files beside the input, or in `--output-dir`, and never replaces a file. Steps that copy or rename your own files print a plan and change nothing until `--apply`.

To write your own flow, list the steps in YAML. An input left out of `uses` takes the nearest earlier output of the same name, so a straight chain needs no wiring:

```yaml
flow: 1
title: Clips and captions
steps:
  - type: audio
  - type: voz
  - type: clips
    with:
      captions: burn
      position: top
      count: 3
  - id: clipfiles
    type: folder
    uses:
      value: clips.files
    with:
      folder: Clips
  - type: captions
  - id: srt
    type: folder
    uses:
      value: captions.srt
    with:
      name: "{{name}}"
```

`da flow check clips.yml` shows how every input is wired, and `da flow new podcast-clips` copies a template out in full to edit. `da docs flows` has every step and rule.

## Pipelines

Commands compose through their JSON. Transcribe once, then cut:

```sh
da voz talk.mp4 --json | da clips talk.mp4 --transcript -
```

`da schema --json` names which command's output feeds which, and `da docs pipelines` covers the rest. desertant never overwrites a file: a second run writes `talk_clear-2.mp4`, and `--force` is the only way around that.

## Folders

A file verb takes several files, or a folder, and loads the model once for all of them:

```sh
da moderator photos/ --json
da ear interviews/ --recursive
```

Under `--json` the result is an array with one entry per file. A file that fails is reported on stderr and the rest still run. The exit code is 1 at the end.

## Docs

`da docs` prints the docs offline. The same docs are in the repo, indexed by `llms.txt`: [open-weight LLMs](docs/llm.md), [writing, targeted editing, locks, and AGENTS.md](docs/editing.md), [local server, Web Chat, and web browsing](docs/serve.md), [chat transcripts and harness integration](docs/transcript.md), [scheduled local tasks](docs/cron.md), [file-integration spec and JSON schemas](docs/integration/README.md), [DiffusionGemma](docs/diffusion.md), [using desertant from an agent](docs/agents.md), the [JSON contracts](docs/json.md), [files and the cache](docs/files.md), [transcripts and captions](docs/voz.md), [speakers](docs/who.md), [photos and video](docs/eye.md), [clips](docs/clips.md), [flows](docs/flows.md), [pipelines](docs/pipelines.md), and [performance](docs/performance.md).

## License

The Desert Ant CLI, Desert Ant SDK, Ant Kernels runtime, Ant Stride, and specialized models ship under the [Desert Ant Labs Source-Available License](https://license.desertant.com/). Each converted open-weight language model keeps its upstream Apache-2.0 license.
