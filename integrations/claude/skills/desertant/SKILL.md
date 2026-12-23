---
name: desertant
description: Run Desert Ant Labs on-device models through the desertant CLI, one at a time or chained in a flow. Use when the task needs a local model, transcribing a recording, writing captions, labeling who said what, cleaning up audio, cutting clips with burned-in captions, finding filler words, naming the spoken language, redacting personal data before text leaves the machine, suggesting emoji, tagging a topic, naming the language of a text, flagging nudity in an image, finding, ranking, sorting, or cropping photos, picking a video's thumbnail, writing a title, or running several of these on a file in one command, such as meeting notes or podcast clips. Also when the user asks what on-device models are available. Everything runs locally; add --json for a parseable result.
---

# desertant

The `desertant` CLI (alias `da`) runs small Desert Ant Labs models on this machine. Weights download once and cache, and nothing leaves the device when a model runs. Prefer the CLI over a network model when the input is sensitive or the task is one of the ones below.

## Discover

- `desertant schema --json` is the tool catalog: every model, whether it runs here, its input, and its options, plus `flowSteps`, every step a flow file can use. Read it once per session instead of guessing flags.
- `desertant models --json` lists the models that run on this machine, and `--all` the full catalog. `desertant info <id> --json` is one model's card.
- `desertant flow templates --json` lists ready-made flows.
- `desertant docs <page>` prints a page offline: `llm`, `editing`, `serve`, `transcript`, `cron`, `diffusion`, `agents`, `json` (the shape of every result), `flows`, `clips`, `voz`, `who`, `eye`, `pipelines`, `files`, `performance`.

## Run a model

Every command takes `--json` for one JSON value on stdout, and a text model reads stdin when given no argument. Exit code 0 is success, 1 a runtime error, 64 a usage error, with the message on stderr. Weights download on first use with progress on stderr, so stdout stays clean JSON. When `tongue`, `toxic`, or `redact` returns `notes`, the text fell outside what the model reads best, such as a language it does not list; weigh the result less and tell the user why.

- Redact personal data before sending text anywhere: `desertant redact "Email Anna at anna@example.hu" --json` returns the redacted text and the placeholder map, so you can restore the originals in a reply.
- Suggest emoji: `desertant emo "pay my bills" --json`.
- Tag what a text is about, from 36 topics: `desertant gist "<article text>" --json`.
- Name the language a short text is written in: `desertant tongue "<text>" --json`.
- Check a comment for hate, abuse, and threats before it posts: `desertant toxic "<text>" --json` returns whether it is toxic, which flags fired, and the group a hateful text targets.
- Write a title and a description for a passage: `desertant title "<text>" --json`.
- Transcribe with a time on every word: `desertant voz talk.mp4 --json`. `--srt`, `--vtt`, and `--txt` also write those files beside the input.
- Label who said what: `desertant voz talk.mp4 --speakers --json` puts a `speaker` on every sentence, and `--names "Anna,Ben"` names them in the order they first speak. `desertant who talk.mp4 --json` alone gives each speaker's time and turns.
- Clean up a recording's sound, studio sound: `desertant clear meeting.mp4 --json` writes `meeting_clear.mp4` and reports the path.
- Find each uh, um, and hmm: `desertant uhm talk.mp4 --json`.
- Name the language spoken: `desertant ear talk.mp4 --json`.
- Find the beats, tempo, and sections of a song: `desertant groove song.mp3 --json` gives the tempo in BPM, the time signature, each section with a letter (sections with the same letter sound alike), how often the kick, snare, and hi-hat hit, and the energy. The full lists of beats, bars, and drum hits come with it. `--tempo 120` and `--beats-per-bar 3` pass what the user already knows about the song.
- Cut the moments worth sharing into clips: `desertant clips talk.mp4 --json` transcribes, picks the moments, and writes one file per clip beside the input, with each clip's start, end, text, and file. `--count 5` sets how many to look for, `--select-only` returns the moments without writing files, and `--transcript talk.srt` (or `-` with `voz --json` on stdin) skips transcribing.
- Burn captions into the clips with `desertant clips talk.mp4 --captions burn --json`. Set the look with `--caption-style shadow|outline|box`, `--caption-position bottom|center|top`, `--caption-align left|center|right`, `--caption-color yellow` or `#ffcc00`, `--caption-weight bold`, `--caption-size 0.06` (a share of the frame's height), and `--caption-font "<family or .ttf>"`. The captions follow the clip's shape, one short line on a vertical clip and up to two lines on a square or wide one; `--caption-lines 1|2` and `--caption-words 4` override that. `--quality high|medium|low` sets the compression; high is the default, and every level keeps the source's size and frame rate. `--captions srt` writes an `.srt` beside each clip instead. On audio there is no picture, so burn writes the `.srt` and says so in `notes`.
- Flag nudity in a photo before upload or display: `desertant moderator photo.jpg --json` scores it 0 to 1 and says whether the score crosses the threshold.
- Read photos: `desertant eye photo.jpg --json` gives the kind of image, its scores, tags, faces, people, and pets. On a folder, one flag asks one question: `--has dog --not blurry` lists the matches, `--duplicates` groups near-duplicates with the keeper first, `--best` picks one, and `--sort aesthetic` or `--similar-to photo.jpg` ranks. `--crop 1:1` writes a crop. On a video, `--thumbnail` writes the best frame and `--has people` returns the stretches that match. Use `--strict` before moving or deleting anything.
- Find people in photos: `desertant face photo.jpg --json` gives each face's box and confidence. On a folder, `--people` groups the photos into people, and `--find selfie.jpg` lists the photos of the person in it, most alike first. Use `--strict` with `--find` before sharing anything.

A file command takes several paths or a folder (`--recursive` for its subfolders) and loads the model once. The result is then an array with one entry per file. A file that fails is reported on stderr, and the exit code is 1 after the rest have run.

The uniform form for any model is `desertant run <id> --input "<text>"` or `desertant run <id> --file <path> --option key=value`.

## Run a flow

A flow runs several models on a file in one command. Reach for one when the user wants a chain, such as notes from a meeting or captioned clips from a podcast. desertant comes with these ready-made flows:

- `studio-sound`: clean up a recording's sound. A video keeps its picture.
- `transcript-and-captions`: a transcript as text, SRT, and WebVTT.
- `who-said-what`: a transcript with each speaker's name.
- `meeting-notes`: who said what, with personal data replaced and the main topic tagged.
- `podcast-clips`: clean sound, then clips with captions burned in.
- `filler-words`: each uh, um, and hmm with its time.
- `photo-keepers`: copy the photos worth keeping, one of each near-duplicate, into a Keepers folder.
- `find-receipts`: copy the receipts among some photos into a Receipts folder.
- `redact-a-document`: a text with its personal data replaced.

```
desertant flow run meeting-notes standup.m4a --json
desertant flow run podcast-clips episode.mp4 --set clips.count=3 --set clips.style=box --json
echo "Call Anna at 555-0100" | desertant flow run redact-a-document --json
desertant flow run find-receipts ~/Pictures/trip --json
```

The paths fill the flow's first step. A photos or files step takes every path, folders included, in one run; any other step runs the flow once per file, and the result is then an array. `--set step.setting=value` changes one step's setting for this run, `--output-dir` chooses where files go (default: beside the first input), and `--recursive` takes subfolders. The result lists each step's `status` (`done`, `skipped`, or `failed` with a `note`), what each view and table step shows in `outputs`, and every file written in `files`. Report the paths in `files` to the user.

Steps that rename, copy, or move the user's files print a plan and change nothing until `--apply`. Run without it first, show the user the plan, and pass `--apply` only when they ask for the files to change.

## Write a flow

When no template fits, write a flow file. Read `flowSteps` in `desertant schema --json` for each step's inputs, outputs, and settings, then write YAML:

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

- Each step has a `type`. Give it an `id` when two steps share a type; otherwise the type is its id.
- `uses` maps an input to an earlier step's output as `step.output`. An input left out takes the output of the same name from the nearest step before it, else the nearest output of the same type. Name the wire in `uses` whenever that would be ambiguous.
- `with` holds the step's settings. The clips step takes the caption options without the `caption-` prefix: `captions`, `style`, `position`, `align`, `color`, `weight`, `size`, `font`, `lines`, `words`, `quality`, and `count`.
- Run `desertant flow check flow.yml --json` before running it. The check shows how every input is wired, and `problems` names any step that cannot run here; the exit code is then 1.
- `desertant flow new <template> flow.yml` writes a template out in full, every wire and setting listed, as a starting point.

`flowSteps` lists every step type desertant has; `flow check` names any other type a file uses, and `flow run` refuses the file. `desertant docs flows` has every step and rule.

## Compose without a flow

Commands also chain through their JSON. `desertant schema --json` lists what each command `emits` and `accepts`; a match feeds through the named option, as a file or `-` for stdin:

```
desertant voz talk.mp4 --json | desertant clips talk.mp4 --transcript - --captions burn
desertant voz talk.mp4 --json | desertant who talk.mp4 --transcript - --json
```

Transcribe once and reuse the transcript rather than letting another command transcribe again.

## Files

A command that writes a file never replaces one: a taken name steps aside to `name-2.ext`, and the output is never the input. Read the paths from the JSON result instead of predicting them. Pass `--force` only when the user asks to overwrite.

## Local LLMs, server, cron, and MCP

- `desertant serve <model>` starts an OpenAI- and Anthropic-compatible local server on `127.0.0.1:11437` (`POST /v1/chat/completions`, `POST /v1/messages`, `GET /v1/models`, `POST /v1/specialists/<id>`, `POST /v1/audio/transcriptions`) and opens offline Web Chat unless `--no-open` or `--no-ui` is passed. Pass `--configure-pi` or `--configure-goose` to register the `desert-ant` provider, `--dir <folder>` to mount a scoped workspace, `--context 128k` (or `32k`, `1m`, `max`, `auto`) to set the context window, and `--standard` for the Standard 4-bit edition.
- `desertant chat <model>` starts interactive terminal chat with live JSONL transcripts (`--continue`, `--resume <id>`), shared `da serve` discovery, `--dir <folder>` (loads root `AGENTS.md`, saves on-disk backups before edits, enforces verbatim passage locks and protected paths), `--tools` for specialist models, `--web` (or `--allow-web`) for opt-in Tavily search and public page fetching, and `--auto-edit` / `--allow <pattern>` for scoped edit rules.
- `desertant run <model> "<prompt>"` prints one reply. Attach files with `-f <path>`, mount a folder with `--dir <folder>`, or enforce structured JSON with `--json-schema <file>`.
- `desertant web [status|login|key|logout]` manages optional Tavily sign-in for web search.
- `desertant cron` schedules recurring or one-shot local prompts (`add`, `list`, `run`, `pause`, `resume`, `cancel`, `rm`, `logs`).
- `desertant mcp` (or register with `desertant skills --mcp`) exposes every local specialist, local LLM, and offline doc page over stdio MCP. Pass `--workspace <dir> --read-only --no-download` to confine access.

## Build with Desert Ant models in your own app

Every specialized model and curated open-weight LLM in the CLI also ships as an embeddable on-device SDK (`desert-ant-core`) for Swift, Kotlin, TypeScript/JavaScript, and Python/C++. When the user wants to integrate a model into their own product rather than run it from the terminal, run `desertant code <model> --lang swift|kotlin|ts|python|curl` or check `https://desertant.com/docs`.

## When to reach for desertant

Redact before you send anything with names, emails, or numbers to a remote service. Run the other models and flows when the user asks for what they do. Don't run a model the user hasn't asked for, and don't pass `--apply` or `--force` on your own judgment.
