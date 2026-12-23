# Open-weight LLMs

Chat with, run, serve, and benchmark nine open-weight language models on your machine.

```sh
da chat qwen3.5-4b
da run gemma-4-e4b "Summarize these release notes" -f CHANGELOG.md
da serve qwen3.5-4b
```

A model downloads on first run. `da pull <model>` downloads it ahead of time.

## Models

| Model | Id | Silver / Standard download | Silver / Standard min memory |
| --- | --- | --- | --- |
| Qwen4-35B-A3B | `qwen4-35b-a3b` | 20.62GB / 27.40GB | 32GB / 32GB |
| Muse Glimmer 1.5 | `muse-glimmer-1.5` | 16.25GB / 14.60GB | 24GB / 24GB |
| Inkling-2-Mini | `inkling-2-mini` | 10.67GB / 17.78GB | 16GB / 24GB |
| Qwen3.5-9B | `qwen3.5-9b` | 4.79GB / 5.19GB | 8GB / 12GB |
| Qwen3.5-4B | `qwen3.5-4b` | 2.16GB / 2.44GB | 4GB / 6GB |
| Gemma 4 E4B | `gemma-4-e4b` | 5.26GB / 5.75GB | 6GB / 8GB |
| Gemma 4 E2B | `gemma-4-e2b` | 3.75GB / 3.88GB | 4GB / 6GB |
| Ministral 3 3B | `ministral-3-3b` | 1.74GB / 2.06GB | 3GB / 4GB |
| DiffusionGemma-26B-A4B-it | `diffusion-gemma-26b` | 11.37GB / 14.23GB | 16GB / 24GB |

`da models --group llm` lists the models this machine can run. `da info <model>` says whether a model fits and whether it's downloaded. [DiffusionGemma](diffusion.md) covers that model's settings, [editing.md](editing.md) covers working folders, locks, backups, and `AGENTS.md`, and [serve.md](serve.md) covers Web Chat, opt-in web browsing, Tailscale, and the local API.

## Silver and Standard

Every command runs Desert Ant Silver, the smaller edition. To run the Standard edition, name it:

```sh
da chat qwen3.5-4b --standard
da chat qwen3.5-4b --edition standard
da chat qwen3.5-4b:standard
```

`chat`, `run`, `serve`, `bench`, `pull`, `info`, and `code` take the same flags.

`da cache` prints the cache folder and reclaimable space. `da cache prune` previews stale partial downloads and superseded model revisions (`--yes` removes them without touching saved chats). `da cache location` switches between the local drive, a mounted external SSD, or a custom folder. `da rm <model>` deletes one model's files, every edition unless you pass `--standard` or `--silver`. `da cache --clean` deletes every downloaded model.

## Commands

- `da chat <model>`: chat in the terminal. `--continue` resumes the last session, `--resume <id>` reopens a specific chat on its model and folder with full tool history (and `--fork` copies an already-open chat into a new session instead of colliding with another process), `-n/--name <title>` names the chat, `--server <url>` (or automatic discovery of a running `da serve`) shares one loaded model across sessions and waits for the server to come back across restarts, `--dir <folder>` connects a single working folder with fast 3-tier search (`rg`, `git grep`, or multi-core raw-byte scanning with `symbols: true`), streaming large-file reads, targeted editing up to 4MB, durable disk backups, line locks, `workspace_git`, and automatic `AGENTS.md` loading, `--tools` lets the model call Desert Ant models such as Voz and Redact, and `--web` lets it search the web (Tavily) and read public web pages. Supports `/context` (live token breakdown and no-op resize skip), `/compact [--fast]` (instant deterministic ledger rollup plus archived tool outputs expandable via `context_expand`), `/git`, `/diff`, `/web`, and `/cron` (`/schedule`). Chat writes a live JSONL transcript and asks single-key `? ` approvals before each file edit, mutating Git action, and web request; see [transcript.md](transcript.md) for the format and `--capabilities` / `--list-commands`.
- `da sessions list [--json] [--dir <folder>]`: list saved chats with title, folder, model, turn count, transcript path, and any live `openPid`. Saved chats are never automatically deleted.
- `da paths --json [--dir <folder>]`: print canonical cache, config, status, session, server, and workspace state paths for external tools.
- `da web`: inspect or set up optional Tavily sign-in for web search (`da web status`, `da web login`, `da web key`, `da web logout`). Web search works right away without an account; signing in gives 1,000 free searches a month. See [serve.md](serve.md).
- `da cron`: schedule recurring or one-shot local prompts (`da cron add`, `list`, `run`, `pause`, `resume`, `cancel`, `rm`, `logs`); see [cron.md](cron.md).
- `da run <model> "<prompt>"`: print one reply. `-f` attaches a file, `--dir <folder>` grants scoped folder tools and loads `AGENTS.md`, `--allow-all` (alias `--yolo`) approves all edits and commands without a terminal for unattended runs, `--max-rounds <n>` caps tool rounds (`0` is unlimited by default), `--command-timeout <seconds>` sets the default `workspace_run` timeout (1 to 600s), and `--json-schema schema.json` makes the reply match a JSON schema.
- `da serve <model>`: start an OpenAI- and Anthropic-compatible server and open the offline web chat (with a split-pane Markdown Preview, direct inline editor, paragraph locking, word-level diffs, durable snapshot History, and one-click `AGENTS.md` setup) in your browser. The browser stays closed over SSH, in CI, with `--tailscale`, `--tailscale-https`, or a `--host` other than loopback, and on Linux without `DISPLAY` or `WAYLAND_DISPLAY`. `--open` opens it anyway, and `--no-open` or `DESERTANT_NO_OPEN=1` keeps it closed.
- `da bench <model>`: measure speed and memory. `da bench --all` measures every downloaded model.
- `da pull <model>`: download a model.
- `da rm <model>`: delete a downloaded model. `--standard` or `--silver` deletes only that edition.
- `da code <model>`: print code that runs the model from your app, such as `.qwen35_4B` for the Swift SDK, or `.qwen35_4BStandard` with `--standard`.

To run a local `.antk` file, pass its path instead of an id, or set `DAL_LLM_DIR` to a folder of `.antk` files.

`--temp` sets the temperature (default 0.6, 0 for greedy), `--seed` the seed, `--max-tokens` an optional reply limit (uncapped by default, filling the remaining context window), and `--context` the context window (`auto`, `max`, shorthands like `32k`, `128k`, `1m`, or an exact token count). Inside `da chat`, `/context` inspects or changes the window live.

## Backends

`--backend` takes `auto` (default), `gpu`, `metal`, `cuda`, `vulkan`, or `cpu`.

- Mac: Metal.
- Linux with an NVIDIA driver: CUDA. The install script adds the CUDA library, and `da doctor` shows whether it loaded. `DESERTANT_CUDA=0` skips it.
- Other Linux and Windows machines with a GPU: Vulkan. If the GPU stops responding, the run moves to the CPU.
- No usable GPU: CPU.

desertant checks memory and disk before a download and stops if the model doesn't fit. `--no-hardware-check` skips the check.

## Downloads in the web chat

The model picker in the web chat lists the models you can download below the downloaded ones, each with its download size. A model too large for this machine shows the reason instead of a Download button. Click Download to fetch a model, and the chat switches to the model when the download finishes.

The server takes the same downloads at `POST /api/pull`, in Ollama's pull format, so an Ollama client can pull through it too:

```sh
curl -N -X POST localhost:11437/api/pull -d '{"model":"gemma-4-e2b"}'
```

Each line of the reply is one JSON object. While the file downloads, a line reads `{"status":"pulling 3f1c...","digest":"sha256:...","total":N,"completed":M}`, and the last line is `{"status":"success"}`. A failure ends the stream with `{"error":"..."}`. Send `"stream":false` to get one reply when the download ends. A pull runs the same download as `da pull`: Desert Ant Silver unless the server runs Standard or the name ends in `:standard`, with the same memory and disk check.

Downloads work while the server listens on this machine (127.0.0.1 by default) and from your other devices signed into your own Tailscale account over `--tailscale-https`. With `--tailscale` (plain HTTP), `--tailscale-https --public`, or a `--host` other than loopback, the picker hides Download and `/api/pull` answers 403. A page from another website can't start a download in your browser. A second pull of a model that is still downloading gets a 409. If the client disconnects, the download still finishes in the server.

## Context and compaction

Every model has two numbers that matter during a long chat:

- **Context window** (for example `64K` or `128K`): the total token capacity allocated in memory for the session. Change it with `--context` or `/context <size>`.
- **Compact at** (the tick mark on the context bar): the active token limit where older turns are compacted automatically so the model stays sharp and fast.

Smaller local models lose accuracy and slow down long before filling a 64K or 128K window, so the CLI sets this limit by model size:

- Small models (up to 4B): up to `12K` tokens
- Medium models (8B to 35B): up to `32K` tokens
- Large models: up to `64K` tokens

When a conversation crosses that mark, older turns and large tool outputs fold into a compact summary in a few milliseconds while your recent turns stay verbatim and full tool outputs remain saved on disk. Run `/context` in `da chat` to inspect usage, `/context artifacts` and `/context expand <id>` to pull any saved output back into view, or `/compact` (or **Compact now** in web chat) to compact on demand.

## SDK

To run these models from your own app, see the [LLM guide in desert-ant-core](https://github.com/Desert-Ant-Labs/desert-ant-core/blob/main/docs/llm.md).
