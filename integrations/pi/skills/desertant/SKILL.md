---
name: desertant
description: Run Desert Ant Labs on-device language models and specialist models through the desertant CLI (da). Use for local LLM chat, one-shot prompts, OpenAI and Anthropic compatible serving, MCP tool access, transcribing recordings, cutting clips with burned-in captions, cleaning up audio, finding filler words, naming spoken or written languages, labeling speakers, redacting personal data, suggesting emoji, tagging topics, flagging hate speech or nudity, analyzing or finding photos, picking video thumbnails, writing titles, or chaining models in flows. Everything runs on device; add --json for parseable output.
---

# desertant

The `desertant` CLI (alias `da`) runs Desert Ant Labs open-weight language models and specialist models on this machine. Weights download once and cache locally, and nothing leaves the device when a model runs. Call commands with the bash tool.

## Discover

- `da schema --json` prints the tool catalog: every specialist model, whether it runs on this machine, its input, its options, and `flowSteps`. Read it once instead of guessing flags.
- `da models --json` lists models that run on this machine, `da models --group llm --json` lists open-weight LLMs (including local cache paths), and `--all` shows the full catalog. `da info <id> --json` shows one model's card and memory fit.
- `da doctor --json` checks hardware, compute backends (Metal, CUDA, Vulkan, CPU), disk space, and cache readiness.
- `da flow templates --json` lists ready-made flows.
- `da docs <page>` prints offline docs: `llm`, `editing`, `serve`, `diffusion`, `agents`, `cron`, `transcript`, `json`, `flows`, `clips`, `voz`, `who`, `eye`, `pipelines`, `files`, `performance`.

## Open-weight LLMs and local server

- `da serve <model>` starts an OpenAI- and Anthropic-compatible local server on `127.0.0.1:11437` (`POST /v1/chat/completions`, `POST /v1/messages`, `GET /v1/models`, `GET /health`, `POST /v1/specialists/<id>`, `POST /v1/audio/transcriptions`) and opens offline Web Chat unless `--no-open` or `--no-ui` is passed. Pass `--configure-pi` to write or update the `desert-ant` provider in `~/.pi/agent/models.json`, `--configure-goose` to write Goose's `custom_providers/desert-ant.json`, `--dir <folder>` to mount a scoped workspace, `--context 128k` (or `32k`, `1m`, `max`, `auto`) to set the context window, and `--standard` for the Standard 4-bit edition instead of Desert Ant Silver.
- `da chat <model>` starts an interactive terminal chat session. It auto-discovers a running `da serve` from `~/.cache/desert-ant/servers/*.json` to share one loaded model, supports `--continue` and `--resume <id>`, connects a single sandboxed folder with `--dir <folder>` (loading root `AGENTS.md`, saving on-disk backups before edits, and enforcing verbatim passage locks and protected paths), enables specialist tools with `--tools`, enables opt-in Tavily web search with `--web` (`--allow-web` skips per-request prompts), and supports `--auto-edit` and `--allow <pattern>` for scoped rules.
- `da run <model> "<prompt>"` prints one reply. Attach files with `-f <path>`, mount a folder with `--dir <folder>`, or enforce structured output with `--json-schema <file>`.
- `da pull <model>` downloads weights ahead of time, `da rm <model>` removes cached weights, `da cache` inspects or moves the cache location, and `da bench <model>` measures prompt and decode speed.
- `da web [status|login|key|logout]` manages optional Tavily sign-in for web search.
- `da cron` schedules recurring or one-shot local prompts (`add`, `list`, `run`, `pause`, `resume`, `cancel`, `rm`, `logs`).
- `da mcp` serves every local specialist, local LLM, and offline doc page over stdio MCP. Pass `--workspace <dir> --read-only --no-download` to confine access.
- `da skills [claude|codex|pi] [--global] [--mcp]` installs Desert Ant skills for coding agents and registers `da mcp` when `--mcp` is passed.
- `da code <model> --lang swift|kotlin|ts|python|curl` prints integration code for embedding the model in an app with `desert-ant-core`.

## Specialist models

Every specialist command takes `--json` for one JSON value on stdout, and text models read stdin when given no argument. Exit code 0 means success, 1 means a runtime error, and 64 means a usage error, with messages on stderr. Weights download on first use with progress on stderr so stdout stays valid JSON. When `tongue`, `toxic`, or `redact` returns `notes`, the input fell outside its best-supported scope; weigh the result accordingly and tell the user why.

- `da redact "<text>" --json` replaces names, emails, and numbers with placeholders and returns the map. Redact before sending sensitive text to any remote service.
- `da emo "<text>" --json` suggests emoji.
- `da gist "<text>" --json` tags the topic from 36 categories.
- `da tongue "<text>" --json` names the language of a text across 84 languages.
- `da toxic "<text>" --json` flags hate, abuse, and threats and names the targeted group.
- `da title "<text>" --json` writes a title and short description.
- `da voz <file> --json` transcribes a recording with word-level timestamps; `--srt`, `--vtt`, or `--txt` writes caption files beside the input.
- `da voz <file> --speakers --json` labels each sentence with its speaker, and `--names "Anna,Ben"` names them in order of first speech. `da who <file> --json` returns per-speaker time and turns.
- `da clear <file> --json` gives a recording studio sound and reports the output path. Video inputs keep their picture.
- `da uhm <file> --json` finds filler words (`uh`, `um`, `hmm`) with frame-precise spans.
- `da ear <file> --json` names the spoken language across 102 languages.
- `da groove <file> --json` finds tempo, time signature, sections, drum hits, beats, bars, and energy of a song.
- `da clips <file> --json` cuts shareable moments into clips and reports each clip's start, end, text, and file path. `--count 5` sets the clip count, `--select-only` returns timestamps without cutting files, and `--transcript <file>` skips transcribing.
- `da clips <file> --captions burn --json` burns captions into each clip. Configure the look with `--caption-style shadow|outline|box`, `--caption-position bottom|center|top`, `--caption-align left|center|right`, `--caption-color`, `--caption-weight`, `--caption-size`, `--caption-font`, `--caption-lines`, `--caption-words`, and `--quality high|medium|low`. `--captions srt` writes an `.srt` beside each clip instead.
- `da moderator <image> --json` scores an image for nudity and reports whether it crosses the threshold.
- `da eye <photo> --json` describes a photo, scores quality, and lists tags, faces, people, and pets. On a folder, `--has dog --not blurry` filters matches, `--duplicates` groups near-duplicates, `--best` picks one, and `--sort aesthetic` ranks. `--crop 1:1` writes a crop. On video, `--thumbnail` writes the best frame. Pass `--strict` before moving or deleting files.
- `da face <photo> --json` detects faces in a photo. On a folder, `--people` groups photos by person, and `--find selfie.jpg` lists matching photos. Pass `--strict` with `--find` before sharing results.

File commands accept multiple paths or a folder (`--recursive` for subfolders), load the model once, and return a JSON array. The uniform syntax for any model is `da run <id> --input "<text>"` or `da run <id> --file <path> --option key=value`.

## Flows and JSON chaining

Run a flow when a task chains several models on a file. Built-in flows: `studio-sound`, `transcript-and-captions`, `who-said-what`, `meeting-notes`, `podcast-clips`, `filler-words`, `photo-keepers`, `find-receipts`, and `redact-a-document`.

```bash
da flow run meeting-notes standup.m4a --json
da flow run podcast-clips episode.mp4 --set clips.count=3 --set clips.style=box --json
```

Pass `--set step.setting=value` to override step settings and `--output-dir <dir>` to choose the output folder. Steps that rename, copy, or move user files print a plan and change nothing until `--apply`: show the plan first and pass `--apply` only when the user asks.

To write a custom flow, read `flowSteps` from `da schema --json`, write YAML with `flow: 1` and `steps`, and validate it with `da flow check <file> --json` before running. Start from a template with `da flow new <template> <file>`.

Commands also chain directly through JSON:

```bash
da voz talk.mp4 --json | da clips talk.mp4 --transcript - --captions burn --json
```

Commands that write files never overwrite an existing file: a colliding name shifts to `name-2.ext`, so read output paths from the JSON result. Pass `--force` or `--apply` only when the user asks.

## SDK

Every specialist model and curated open-weight LLM in the CLI ships in the `desert-ant-core` SDK for Swift, Kotlin, TypeScript/JavaScript, and Python/C++. Run `da code <model> --lang swift|kotlin|ts|python|curl` or see `https://desertant.com/docs`.
