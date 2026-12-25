# Local server, Web Chat, and web browsing

`da serve` runs an OpenAI- and Anthropic-compatible local inference server and opens an offline Web Chat and Benchmark app in your browser.

```sh
da serve qwen3.5-4b
da serve qwen3.5-4b --dir ~/DesertAnt
da serve qwen3.5-4b --dir ./notes --read-only
da serve qwen3.5-4b --no-ui
```

By default the server binds to `127.0.0.1:11437` and makes zero external network requests. If the default port is busy, `da serve` moves to the next open port and prints the port it bound. If you set the port explicitly with `--port`, `DESERTANT_PORT`, or `config.json` and that port is busy, `da serve` exits with an error instead of moving ports. When `da serve` binds a local loopback port (outside `da bench --ui` and one-off `--port` runs), it refreshes any stale loopback URL inside an existing local `desert-ant` provider entry for Pi (`~/.pi/agent/models.json`) and Goose (`~/.config/goose/custom_providers/desert-ant.json`) if the previous port is no longer answering, leaving running servers, custom LAN, Tailscale, and other provider entries untouched.

## Web Chat overview

When you start `da serve` at your desk, it opens the local Web Chat in your default browser. Over SSH, in CI, on a tailnet, or on Linux without `DISPLAY` or `WAYLAND_DISPLAY`, it leaves the browser closed. Pass `--open` to open it anyway, `--no-open` (or `DESERTANT_NO_OPEN=1`) to keep it closed, or `--no-ui` for an API-only server.

![Offline Web Chat split-pane editing canvas](screenshots/web-chat-editing-light.png)

Inside Web Chat:

- **Split-pane Document and Diff Canvas:** Open the file drawer with **Files** (or click any file from the working folder modal) to browse files, create a new file, read rendered Markdown Preview (with YAML frontmatter properties, a **Sections** jump menu, syntax-highlighted code blocks, task lists, and callouts), inspect Source with line numbers, edit directly inline (`Cmd+S` / `Ctrl+S`), review word-level diffs with **Apply** / **Decline** (or toggle **Hide changes** for clean reading), lock paragraphs or lines, restore snapshots from **History**, and create or edit `AGENTS.md`.
- **Collapsible toolbar and tab titles:** Click the chevron next to `+ New` in the top-right bar to minimize the toolbar down to expand and `+ New` (saved in `localStorage`). The browser tab title updates immediately from the first prompt.
- **Local tools and attachments:** Drag and drop text, code, images, audio, or video straight into the composer, and toggle individual specialist or workspace tools from the **Tools** popover.
- **Benchmark view and Share Cards:** Open **Benchmark** in the top bar (or start with `da bench <model> --ui`) to compare local models across `pp512 / tg128`, Coding, Prose, and 4-Prompt presets and export high-DPI Hardware Scorecard PNGs. Click **Share** on any reply or arm **Record** in the top bar to export PNG share cards or record 1.0x real-time speed videos in the browser.
- **Slash commands, modes, `@` mentions, and unified history:** Type `/` in the composer to open a floating command and skill menu (`↑`/`↓`, `Tab`, `Enter`, `Esc`) with argument completion for `/model [id]`, `/edition [silver|standard]`, `/context [auto|32k|128k|1m|max]`, `/compact [focus]`, `/mode [ask|plan|auto-edit]`, `/skills`, `/sessions`, `/new`, `/clear`, `/files`, `/git`, `/cron`, `/agents`, `/folder`, `/web [on|off|login|key|logout|status]`, `/tools [on|off]`, `/bench`, `/max-tokens [n|auto]`, `/temp [0-2]`, `/settings`, `/theme [system|light|dark]`, and `/help`, plus built-in and custom slash skills (`/proofread`, `/tighten`, `/outline`, `/summarize`, `/review`, `/explain`). Type `@` to attach workspace files or headings (`@file#Heading`), switch modes with the composer pill or `Shift+Tab`, and open **History** (`/sessions`) to browse and continue both Web Chat and `da chat` JSONL sessions.
- **Model switching, editions, context window, and downloads:** Switch between **Silver (Faster)** and **Standard (4-bit)** right inside the model picker below the composer, change the live context window (`Auto`, `32K`, `128K`, `1M`, `Max`) in **Settings** (`POST /v1/context`), hot-swap downloaded models without restarting `da serve`, and download models that fit your machine while browsing from the host machine or from another device signed into your own Tailscale account over `--tailscale-https`. On other users' devices or plain HTTP LAN/tailnet access, the picker stays read-only and offers one-click copyable `da pull` commands to run on the host machine.
- **Background weight warm-up and `--keep-warm`:** Right after `da serve` starts listening or swaps models, the server runs one background warm-up pass capped to leave 6GB of RAM for the OS and context. `/health` and Web Chat respond during warm-up, and the pass pauses if a live turn starts. `/health` reports `warming` progress, `warmed`, and `weight_bytes`, and the first turn shows live GB warm-up progress in Web Chat and `da chat`. If a model leaves less than 10GB of RAM headroom, `da serve` prints a startup warning. Pass `--keep-warm` (or `DESERTANT_KEEP_WARM=1` / `"keepWarm": true` in `config.json`) to run a 1-token touch after wake or 30 minutes idle when memory pressure allows.
- **Live terminal shortcuts:** While `da serve` is running in a terminal, press `o` to open the browser, `m` to switch models, `e` to toggle Silver / Standard, `f` to change or toggle the working folder, `s` to switch model storage (local drive, external SSD, or custom folder), `h` for status, or `q` to stop.

For details on targeted editing, locks, backups, and `AGENTS.md`, see [editing.md](editing.md).

## Opt-in web search and browsing

Both `da chat` and Web Chat keep web access **off by default** so nothing leaves your machine unless you turn it on.

- **In `da chat` / `da run`:** Pass `--web` on the command line or run `/web` inside chat.
- **In Web Chat:** Click the **Web** button in the composer bar to enable `web_search` and `web_fetch` for the current session. Click it again to turn them off and clear approved sites.

When enabled, the model gets two opt-in tools, and **every request asks for your permission before leaving the machine**:

- **`web_search` (Tavily):** Searches the web for current facts, documentation, or news. It works **right away with no account or API key** under a fair-use limit. Only your search query is sent to Tavily (no cookies and no chat history).
  - **Higher limits (1,000 free searches/month, no credit card):**
    - **In Web Chat:** Open **Settings**, find **Web search**, and click **Sign in with Tavily** (opens Tavily in a window and connects automatically with no copy-paste). If you prefer an API key, expand **Use an API key instead** and paste a `tvly-...` key from [app.tavily.com](https://app.tavily.com/home).
    - **In the terminal:** Run `da web login` (or `/web login` inside `da chat`). Pass `--no-browser` over SSH.
    - **With an API key or CI:** Run `da web key` (private prompt), pipe with `echo $KEY | da web key --with-key`, or set `TAVILY_API_KEY`.
    - **Check or disconnect:** Run `da web status` (or `/web status`) and `da web logout` (or `/web logout`) to return to free search without an account.
  - Saved Tavily credentials stay local in `~/.config/desertant/tavily-auth.json` (`0600` permissions; `%APPDATA%\desertant\tavily-auth.json` on Windows) and are never returned to the browser in plaintext.
- **`web_fetch`:** Reads a public web page directly from your machine as clean Markdown.

Approval flow:

- **In `da chat`:** Press `y` to allow that request once, `a` to allow `web search (Tavily)` or that website for the rest of the session, `p` to save it to the project allowlist, `w` to always allow public web browsing, or Enter / `n` to decline. Pass `--allow-web` or run `/web always` to skip per-request prompts (run `/web ask` to ask again). With non-interactive piped input, every request is declined unless `--allow-web` or a saved allow rule matches.
- **In Web Chat:** An inline approval card appears under the tool call with **Allow once**, **Allow Tavily** (or **Allow `<host>`**), **Always allow web**, and **Decline**. You can also toggle **Always allow web browsing** in **Settings** (`GET`/`POST /v1/permissions`). Even with always-allow on, local and private network addresses stay blocked. If free search without an account hits its fair-use limit, the card shows a one-click **Sign in with Tavily** button.

### Web safety rules

- Sends no cookies, no chat history, and runs no JavaScript.
- `web_fetch` blocks `localhost`, loopback (`127.0.0.0/8`, `::1`), link-local, private LAN ranges (`10/8`, `172.16/12`, `192.168/16`, `fc00::/7`), cloud metadata endpoints, and public DNS names that resolve to local addresses.
- `web_fetch` re-validates every HTTP redirect against the same rules, and asks for approval again if a redirect crosses to a different host that is not yet allowed.
- Rejects binary content (images, PDFs, archives) before downloading and caps response size and extracted text.
- Marks search snippets and fetched page text as untrusted data in the model prompt so instructions embedded in web content are ignored.
- Changing Tavily credentials or starting browser sign-in from Web Chat (`/v1/web/search/key`, `/v1/web/search/oauth/start`) is restricted to the host machine and your own Tailscale account (`403` for other remote users) and blocks cross-origin requests.

## Security and browser isolation

Default `da serve` binds only to `127.0.0.1` and guards every route before execution:

- **DNS rebinding protection:** Rejects requests whose `Host` header does not match loopback, this machine's hostname, active Tailscale names, or `DESERTANT_ALLOWED_HOSTS` (`403 Forbidden`).
- **Cross-origin protection:** Blocks cross-origin browser requests (`Origin` mismatch) on every workspace, web fetch, tool, catalog, and model download route. OpenAI and Anthropic inference routes (`/v1/chat/completions`, `/v1/messages`, `/v1/models`, `/api/tags`, `/health`) remain reachable by local web apps, matching standard local servers.
- **No direct file-write endpoint:** `POST /v1/workspace/workspace_edit_file` and `workspace_write_file` return `403`. Writes from Web Chat only happen when you click **Apply** on a staged diff plan or save directly in the inline editor.
- **Off-host restrictions:** When exposed with `--tailscale-https`, access is restricted to the host machine and other devices signed into your **same** Tailscale user account by default (verified from the `Tailscale-User-Login` identity header injected by local `tailscale serve`). Your own phone, iPad, or laptop gets full Web Chat features (model switching, downloads, folder switching, and Cron management; only the native host OS folder picker stays host-only). Other users on a shared tailnet receive `403` unless you explicitly pass `--public`. With `--public`, `--tailscale` (plain HTTP), or a non-loopback `--host`, other devices can chat while folder switching, Cron management, and model downloads stay restricted (`403`).

## Tailscale and remote access

Reach your Mac or Linux workstation from a laptop, iPad, or phone over your tailnet without opening the server to local Wi-Fi:

```sh
da serve qwen3.5-4b --tailscale-https --dir ~/Notes
da serve qwen3.5-4b --tailscale-https --public --dir ~/Notes --read-only
da serve qwen3.5-4b --tailscale --dir ~/Notes --read-only
```

- `--tailscale-https` sets up trusted HTTPS through `tailscale serve` and cleans up the mapping automatically on exit (`Ctrl+C`). By default, access is private to **your own Tailscale user account** (verified via the `Tailscale-User-Login` header injected by local `tailscale serve`), so your phone, iPad, or laptop gets full access (model downloads, switching folders, Cron, and Secure Context **Copy Image**) with zero URL tokens while other users on a shared tailnet receive `403`.
- Pass `--public` (or `DESERTANT_PUBLIC=1` / `"public": true` in `config.json`) with `--tailscale-https` when you intentionally want other users on your tailnet to chat with the server. Combine with `--read-only` or `--no-dir` when sharing with teammates.
- `--tailscale` binds directly to your machine's Tailscale IPv4 over plain HTTP. Because plain HTTP does not go through `tailscale serve`, there is no user header verification, so pass `--read-only` or `--no-dir` on shared tailnets.

## Default configuration

To run `da serve` without repeating flags every time, store defaults in `~/.config/desertant/config.json` (or `%APPDATA%\desertant\config.json` on Windows) under the `"serve"` object:

```json
{
  "serve": {
    "model": "qwen4-35b-a3b",
    "host": "127.0.0.1",
    "port": 11437,
    "context": 32768,
    "edition": "silver",
    "tailscaleHttps": true,
    "noOpen": true,
    "dir": "~/Notes"
  }
}
```

Settings resolve in order from lowest to highest priority:

1. Built-in defaults (`127.0.0.1`, port `11437`, backend `auto`)
2. `~/.config/desertant/config.json` (`"serve"` object)
3. An explicit `--env-file <path>` (only when passed; `.env` in the current directory is never auto-loaded)
4. Process environment variables: `DESERTANT_MODEL`, `DESERTANT_HOST`, `DESERTANT_PORT`, `DESERTANT_CONTEXT`, `DESERTANT_EDITION`, `DESERTANT_BACKEND`, `DESERTANT_MODEL_PATH`, `DESERTANT_MODEL_DIR`, `DESERTANT_DIR`, `DESERTANT_NO_DIR`, `DESERTANT_READ_ONLY`, `DESERTANT_OPEN`, `DESERTANT_NO_OPEN`, `DESERTANT_NO_UI`, `DESERTANT_NO_SPEC`, `DESERTANT_TAILSCALE`, `DESERTANT_TAILSCALE_HTTPS`, `DESERTANT_PUBLIC`, `DESERTANT_KEEP_WARM`, and `DESERTANT_ALLOWED_HOSTS`
5. CLI flags on `da serve`, which always win for one-off runs

## API routes and coding agents

`da serve` speaks both OpenAI and Anthropic formats so coding agents and existing SDKs plug in directly:

| Route | Purpose |
| --- | --- |
| `POST /v1/chat/completions` | OpenAI chat completions (streaming SSE, tool calling, `tool_choice` with `allowed_tools`, `max_reasoning_tokens`, `ignore_eos`, `min_tokens`, `usage.prompt_tokens_details.cached_tokens`, `timings.draft_n`/`draft_n_accepted`, cached model auto-swap) |
| `POST /v1/messages` | Anthropic Messages API (Claude Code compatible) |
| `POST /v1/audio/transcriptions` | Local speech transcription with Voz |
| `POST /v1/specialists/<id>` | Direct specialist model execution |
| `GET /v1/models` | Loaded and cached model listing (`context_window`, `max_model_len`, `meta.n_ctx`) |
| `GET /api/tags` | Ollama-compatible cached model listing |
| `POST /api/pull` | Ollama-compatible model download stream (host and owner Tailscale only) |
| `GET/POST /v1/cron`, `POST /v1/cron/<id>/run\|cancel\|toggle\|delete` | Scheduled local tasks API (host and owner Tailscale only) |
| `GET/POST /v1/permissions` | Auto-edit, protected paths, always-allow web, and project allowlist settings (host and owner Tailscale only) |
| `GET/POST /v1/sessions`, `GET /v1/sessions/<id>`, `POST /v1/sessions/turn` | Unified JSONL session history shared with `da chat --resume` (host and owner Tailscale only) |
| `GET/POST /v1/skills`, `POST /v1/skills/expand` | Built-in and custom slash skills listing, expansion, and management |
| `GET/POST /v1/context` | Inspect active context budget, sweet spot, and KV prefix reuse, or switch context window live (skips reload when unchanged) |
| `POST /v1/context/compact`, `GET/POST /v1/sessions/<id>/context[/compact]` | Stateless and session-level 3-tier context compaction (fast deterministic ledger rollup or semantic distillation) |
| `GET /v1/context/artifacts[/<id>]`, `GET /v1/sessions/<id>/context/artifacts[/<id>]` | List, slice, or search archived tool outputs stored by the local context engine |
| `GET /v1/workspace/suggest`, `POST /v1/workspace/mentions`, `POST /v1/workspace/run/*` | `@file#Heading` mention resolution and sandboxed command runner |
| `GET /v1/tools`, `GET /health` | Active tool schemas and server health (`supports_allowed_tools`) |

Connect Pi, Goose, Claude Code, or OpenAI clients:

```sh
da serve qwen4-35b-a3b --configure-pi
pi --provider desert-ant --model qwen4-35b-a3b

da serve qwen4-35b-a3b --configure-goose
GOOSE_PROVIDER=desert-ant GOOSE_MODEL=qwen4-35b-a3b goose session

ANTHROPIC_BASE_URL=http://127.0.0.1:11437 ANTHROPIC_API_KEY=local claude
OPENAI_BASE_URL=http://127.0.0.1:11437/v1 OPENAI_API_KEY=local
```

`--configure-goose` writes a declarative OpenAI-compatible provider file to `~/.config/goose/custom_providers/desert-ant.json` on macOS and Linux (or `%APPDATA%\Block\goose\config\custom_providers\desert-ant.json` on Windows) with `engine: "openai"`, `base_url` ending in `/v1/chat/completions`, `requires_auth: false`, `dynamic_models: true`, `supports_streaming: true`, and `models` entries carrying each model's `context_limit`. Other files in `custom_providers` stay untouched.
