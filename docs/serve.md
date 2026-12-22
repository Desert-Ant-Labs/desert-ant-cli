# Local server, Web Chat, and web browsing

`da serve` runs an OpenAI- and Anthropic-compatible local inference server and opens an offline Web Chat and Benchmark app in your browser.

```sh
da serve qwen3.5-4b
da serve qwen3.5-4b --dir ~/DesertAnt
da serve qwen3.5-4b --dir ./notes --read-only
da serve qwen3.5-4b --no-ui
```

By default the server binds to `127.0.0.1:8080` (falling back to the next open port if 8080 is busy) and makes zero external network requests.

## Web Chat overview

When you start `da serve` at your desk, it opens the local Web Chat in your default browser. Over SSH, in CI, on a tailnet, or on Linux without `DISPLAY` or `WAYLAND_DISPLAY`, it leaves the browser closed. Pass `--open` to open it anyway, `--no-open` (or `DESERTANT_NO_OPEN=1`) to keep it closed, or `--no-ui` for an API-only server.

![Offline Web Chat split-pane editing canvas](screenshots/web-chat-editing-light.png)

Inside Web Chat:

- **Split-pane Document and Diff Canvas:** Open the file drawer with **Files** (or click any file from the working folder modal) to browse files, create a new file, read rendered Markdown Preview (with YAML frontmatter properties, a **Sections** jump menu, syntax-highlighted code blocks, task lists, and callouts), inspect Source with line numbers, edit directly inline (`Cmd+S` / `Ctrl+S`), review word-level diffs with **Apply** / **Decline** (or toggle **Hide changes** for clean reading), lock paragraphs or lines, restore snapshots from **History**, and create or edit `AGENTS.md`.
- **Collapsible toolbar and tab titles:** Click the chevron next to `+ New` in the top-right bar to minimize the toolbar down to expand and `+ New` (saved in `localStorage`). The browser tab title updates immediately from the first prompt.
- **Local tools and attachments:** Drag and drop text, code, images, audio, or video straight into the composer, and toggle individual specialist or workspace tools from the **Tools** popover.
- **Benchmark view and Share Cards:** Open **Benchmark** in the top bar (or start with `da bench <model> --ui`) to compare local models across `pp512 / tg128`, Coding, Prose, and 4-Prompt presets and export high-DPI Hardware Scorecard PNGs. Click **Share** on any reply or arm **Record** in the top bar to export PNG share cards or record 1.0x real-time speed videos in the browser.
- **Slash commands with autocomplete:** Type `/` in the composer to open a floating command menu (`↑`/`↓`, `Tab`, `Enter`, `Esc`) with argument completion for `/model [id]`, `/edition [silver|standard]`, `/new`, `/clear`, `/files`, `/agents`, `/folder`, `/web [on|off]`, `/tools [on|off]`, `/bench`, `/max-tokens [n|auto]`, `/temp [0-2]`, `/settings`, `/theme [system|light|dark]`, and `/help`.
- **Model switching, editions, and downloads:** Switch between **Silver (Faster)** and **Standard (4-bit)** right inside the top-left model picker (or click the edition badge), hot-swap downloaded models without restarting `da serve`, and download models that fit your machine while browsing from the host machine or from another device signed into your own Tailscale account over `--tailscale-https`. On other users' devices or plain HTTP LAN/tailnet access, the picker stays read-only and offers one-click copyable `da pull` commands to run on the host machine.
- **Background weight warm-up and `--keep-warm`:** Right after `da serve` starts listening, it sequentially pages the active `.antk` weight file into RAM in the background (so MoE experts are already resident before the first prompt) while `/health` and Web Chat answer immediately. `/health` reports `warming` progress, `resident_ratio`, and `warmed`. If the model leaves less than 10 GB of RAM headroom, `da serve` warns that the OS may evict mapped pages while idle; pass `--keep-warm` (or `DESERTANT_KEEP_WARM=1` / `"keepWarm": true` in `config.json`) to gently re-warm evicted pages after idle periods or system wake.
- **Live terminal shortcuts:** While `da serve` is running in a terminal, press `o` to open the browser, `m` to switch models, `e` to toggle Silver / Standard, `f` to change or toggle the working folder, `s` to switch model storage (local drive, external SSD, or custom folder), `h` for status, or `q` to stop.

For details on targeted editing, locks, backups, and `AGENTS.md`, see [editing.md](editing.md).

## Opt-in web browsing

Both `da chat` and Web Chat keep web browsing **off by default** so nothing leaves your machine unless you turn it on.

- **In `da chat` / `da run`:** Pass `--web` on the command line or run `/web` inside chat.
- **In Web Chat:** Click the **Web** button in the composer bar to enable `web_fetch` for the current session. Click it again to turn it off and clear approved hosts.

When enabled, the model can call `web_fetch` to read a public web page as Markdown, and **every request asks for your approval before leaving the machine**:

- **In `da chat`:** Press `y` to fetch that URL once, `a` to allow that host for the rest of the session, or Enter / `n` to decline. With non-interactive piped input, every fetch is declined.
- **In Web Chat:** An inline approval card appears under the tool call with **Decline**, **Allow `<host>`**, and **Allow once**.

### Web fetch safety rules

- Sends no cookies and runs no JavaScript.
- Blocks `localhost`, loopback (`127.0.0.0/8`, `::1`), link-local, private LAN ranges (`10/8`, `172.16/12`, `192.168/16`, `fc00::/7`), cloud metadata endpoints, and public DNS names that resolve to local addresses.
- Re-validates every HTTP redirect against the same rules, and asks for approval again if a redirect crosses to a different host that is not yet allowed.
- Rejects binary content (images, PDFs, archives) before downloading and caps response size and extracted text.
- Marks fetched page text as untrusted data in the model prompt so instructions embedded in a webpage are ignored.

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
    "port": 8080,
    "context": 32768,
    "edition": "silver",
    "tailscaleHttps": true,
    "noOpen": true,
    "dir": "~/Notes"
  }
}
```

Settings resolve in order from lowest to highest priority:

1. Built-in defaults (`127.0.0.1`, port `8080`, backend `auto`)
2. `~/.config/desertant/config.json` (`"serve"` object)
3. An explicit `--env-file <path>` (only when passed; `.env` in the current directory is never auto-loaded)
4. Process environment variables: `DESERTANT_MODEL`, `DESERTANT_HOST`, `DESERTANT_PORT`, `DESERTANT_CONTEXT`, `DESERTANT_EDITION`, `DESERTANT_BACKEND`, `DESERTANT_MODEL_PATH`, `DESERTANT_MODEL_DIR`, `DESERTANT_DIR`, `DESERTANT_NO_DIR`, `DESERTANT_READ_ONLY`, `DESERTANT_OPEN`, `DESERTANT_NO_OPEN`, `DESERTANT_NO_UI`, `DESERTANT_NO_SPEC`, `DESERTANT_TAILSCALE`, `DESERTANT_TAILSCALE_HTTPS`, `DESERTANT_PUBLIC`, `DESERTANT_KEEP_WARM`, and `DESERTANT_ALLOWED_HOSTS`
5. CLI flags on `da serve`, which always win for one-off runs

## API routes and coding agents

`da serve` speaks both OpenAI and Anthropic formats so coding agents and existing SDKs plug in directly:

| Route | Purpose |
| --- | --- |
| `POST /v1/chat/completions` | OpenAI chat completions (streaming SSE, tool calling, cached model auto-swap) |
| `POST /v1/messages` | Anthropic Messages API (Claude Code compatible) |
| `POST /v1/audio/transcriptions` | Local speech transcription powered by Voz |
| `POST /v1/specialists/<id>` | Direct specialist model execution |
| `GET /v1/models`, `GET /api/tags` | Loaded and cached model listing |
| `POST /api/pull` | Ollama-compatible model download stream (loopback only) |
| `GET/POST /v1/cron`, `POST /v1/cron/<id>/run\|cancel\|toggle\|delete` | Scheduled local tasks API (powers the Cron modal and built-in 15s live ticker) |
| `GET /v1/tools`, `GET /health` | Active tool schemas and server health |

Connect Pi, Claude Code, or OpenAI clients:

```sh
da serve qwen4-35b-a3b --configure-pi
pi --provider desert-ant --model qwen4-35b-a3b

ANTHROPIC_BASE_URL=http://127.0.0.1:8080 ANTHROPIC_API_KEY=local claude
OPENAI_BASE_URL=http://127.0.0.1:8080/v1 OPENAI_API_KEY=local
```
