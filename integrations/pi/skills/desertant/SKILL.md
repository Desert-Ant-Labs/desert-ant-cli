---
name: desertant
description: Run Desert Ant Labs on-device models through the desertant CLI, one at a time or chained in a flow. Use for transcribing a recording, writing captions, cutting clips with burned-in captions, running several models on a file in one command such as meeting notes or podcast clips, cleaning up audio, finding filler words, naming the spoken language, labeling who said what, redacting personal data before text leaves the machine, suggesting emoji, tagging a topic, naming the language of a text, flagging nudity in an image, finding, ranking, or cropping photos, picking a video's thumbnail, or writing a title. Local; add --json for a parseable result.
---

# desertant

The `desertant` CLI (alias `da`) runs small Desert Ant Labs models on this machine, one at a time or chained in a flow. Weights download once and cache, and nothing leaves the device when a model runs. Call it with the bash tool.

These commands show what is available here.

- `desertant schema --json` is the tool catalog: every model, whether it runs here, its input, and its options, plus `flowSteps`, every step a flow file can use. Read it once instead of guessing flags.
- `desertant models --json` lists the models that run on this machine, and `--all` the full catalog.
- `desertant flow templates --json` lists ready-made flows.
- `desertant docs <page>` prints a page offline: `llm`, `editing`, `serve`, `diffusion`, `json` (the shape of every result), `flows`, `clips`, `voz`, `who`, `eye`, `pipelines`.

To run a model, call its command. Every command takes `--json` and reads stdin when given no argument. The exit code is 0 on success, 1 on a runtime error, and 64 on a usage error, with the message on stderr. Weights download on first use with progress on stderr; stdout stays clean JSON. When `tongue`, `toxic`, or `redact` returns `notes`, the text fell outside what the model reads best, such as a language it does not list; weigh the result less and tell the user why.

- `desertant redact "<text>" --json` replaces names, emails, and numbers with placeholders and returns the map. Redact before sending sensitive text to any remote service.
- `desertant emo "<text>" --json` suggests emoji.
- `desertant gist "<text>" --json` tags the topic, from 36.
- `desertant tongue "<text>" --json` names the language the text is written in.
- `desertant toxic "<text>" --json` flags hate, abuse, and threats, and the group a hateful text targets.
- `desertant title "<text>" --json` writes a title and a description (Apple silicon).
- `desertant voz <file> --json` transcribes a recording with a time on every word; `--srt`, `--vtt`, or `--txt` also writes that file beside the input.
- `desertant voz <file> --speakers --json` labels each sentence with its speaker, and `--names "Anna,Ben"` names them in the order they first speak. `desertant who <file> --json` gives each speaker's time and turns.
- `desertant clear <file> --json` gives a recording studio sound and reports the output path. A video keeps its picture.
- `desertant uhm <file> --json` finds the filler words.
- `desertant ear <file> --json` names the language spoken.
- `desertant groove <file> --json` finds the tempo, time signature, sections, drum hits, and energy of a song, with every beat and bar time.
- `desertant clips <file> --json` cuts the moments worth sharing into clips and reports each clip's start, end, text, and file. `--count 5` sets how many, `--select-only` gives timestamps only, and `--transcript <file>` skips transcribing.
- `desertant clips <file> --captions burn --json` draws the captions into each clip. Set the look with `--caption-style shadow|outline|box`, `--caption-position bottom|center|top`, `--caption-align left|center|right`, `--caption-color`, `--caption-weight`, `--caption-size`, and `--caption-font`. The captions follow the clip's shape, one short line on a vertical clip and up to two lines on a square or wide one, and `--caption-lines` and `--caption-words` override that. `--quality high|medium|low` sets the compression; high is the default, and every level keeps the source's size and frame rate. `--captions srt` writes an `.srt` beside each clip instead.
- `desertant moderator <image> --json` scores an image for nudity and says whether the score crosses the threshold.
- `desertant eye <photo> --json` names what a photo is, scores it, and lists its tags, faces, people, and pets. On a folder, `--has dog --not blurry` lists the matches, `--duplicates` groups near-duplicates, `--best` picks one, and `--sort aesthetic` ranks. `--crop 1:1` writes a crop. On a video, `--thumbnail` writes the best frame. Use `--strict` before moving or deleting anything.
- `desertant face <photo> --json` lists the faces in a photo. On a folder, `--people` groups the photos into people, and `--find selfie.jpg` lists the photos of that person. Use `--strict` with `--find` before sharing anything.

A file command takes several paths or a folder (`--recursive` for its subfolders) and loads the model once. The result is then an array with one entry per file. A file that fails is reported on stderr, and the exit code is 1 after the rest have run.

Run a flow when the user wants several models on a file in one go. desertant comes with these ready-made flows: `studio-sound`, `transcript-and-captions`, `who-said-what`, `meeting-notes`, `podcast-clips`, `filler-words`, `photo-keepers`, `find-receipts`, and `redact-a-document`:

```
desertant flow run meeting-notes standup.m4a --json
desertant flow run podcast-clips episode.mp4 --set clips.count=3 --set clips.style=box --json
```

The paths fill the flow's first step; a photos step takes a whole folder in one run, and other flows run once per file. `--set step.setting=value` changes a setting, and `--output-dir` chooses where files go (default: beside the first input). The result lists each step's `status`, what view and table steps show in `outputs`, and every file written in `files`. Steps that rename, copy, or move the user's files print a plan and change nothing until `--apply`: show the plan, and pass `--apply` only when the user asks.

To write a flow, read `flowSteps` in the schema and write YAML: `flow: 1`, then `steps`, each with a `type`, an `id` when two steps share a type, `uses` mapping an input to an earlier output as `step.output`, and `with` for settings. An input left out of `uses` takes the nearest earlier output of the same name, else of the same type. Check it with `desertant flow check <file> --json` before running it; `problems` names any step that cannot run here. `desertant flow new <template> <file>` writes a template out in full as a start, and `desertant docs flows` has every step.

Commands also chain through their JSON: `desertant voz talk.mp4 --json | desertant clips talk.mp4 --transcript -` transcribes once and cuts from that transcript.

A command that writes a file never replaces one: a taken name steps aside to `name-2.ext`, so read the paths from the result. Pass `--force` or `--apply` only when the user asks.

The uniform form is `desertant run <id> --input "<text>"` or `--file <path>`.

`desertant mcp` exposes the same local models and offline docs over stdio MCP (register with `desertant skills --mcp`). `desertant chat <model> --dir <folder>` and `desertant serve <model> --dir <folder>` load a folder's root `AGENTS.md` automatically, save on-disk backups before every edit, and enforce locked lines.

Every specialized model and curated open-weight LLM in the CLI also ships as an on-device SDK (`desert-ant-core`) for Swift, Kotlin, TypeScript/JavaScript, and Python/C++. Run `desertant code <model> --lang swift|kotlin|ts|python|curl` to generate integration code, or see `https://desertant.com/docs`.
