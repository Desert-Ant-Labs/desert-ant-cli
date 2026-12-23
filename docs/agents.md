# Using desertant from an agent

desertant is a command-line tool a coding agent runs through its shell. Specialist commands run as single-shot processes with no background daemon: each call reads its input, runs a model on this machine, and writes one result. For language models and tool integration, `da serve` runs a local OpenAI- and Anthropic-compatible server on `127.0.0.1:11437`, `da chat` writes live JSONL session transcripts, and `da mcp` serves every local tool over stdio MCP.

The user only needs an API key when they use our models in production. Save the key with `desertant auth login`, or set `DAL_API_KEY`.

## Find out what you can call

```
desertant schema --json
```

The catalog of every shipping model: its id, whether it runs on this machine, whether it takes text, a recording, an image, or a photo or video, and its options with a line of help each. The schema is built from the same code the commands run, so a model, option, or exit code listed there exists. Read it once per session rather than guessing flags.

`desertant home --json` is the short form: the verbs that run on this machine, each with its input kind and a line of help. The bare `desertant` shows a person the same list.

`desertant models --json` lists the models that run on this machine; `--all` lists the full catalog, including models with no runner on this machine. `desertant info <id> --json` is one model's card with `runnableHere` and `downloaded`.

`desertant skills` writes your own setup: a skill for Claude Code or Pi, a marked section in `AGENTS.md` for Codex, in the current project (`--global` for the user). Add `--mcp` to register the local `da mcp` stdio server in `.mcp.json` (or `~/.claude.json` with `--global`). `desertant docs skill` and `desertant docs codex` print the same text.

## Local MCP server

`desertant mcp` exposes every local specialist model, local language model (`desertant_llm`, `desertant_models`), offline doc resources (`desertant://docs/<page>`), and workflow prompts over stdio MCP so Claude Code, Pi, Cursor, and Codex can call them without shell glue. Pass `--tools voz,redact --no-llm` to narrow the surface, or `--workspace <dir> --read-only --no-download` to confine paths and block writes and downloads.

## Workspace editing, locks, and `AGENTS.md`

When `da chat`, `da run`, or `da serve` connects a working folder (`--dir <folder>`), it automatically loads `AGENTS.md` from the folder root into the system prompt. File edits go through `workspace_edit_file` (outline-first reads, line ranges, atomic multi-hunk edits), save immutable on-disk backups before writing, and enforce verbatim passage locks (`/lock`, Web Chat paragraph locks, or inline `<!-- da:lock -->` / `// da:lock` markers) and protected paths (`/protect`).

The docs are inside the binary. `desertant docs --json` lists the pages; `desertant docs json --json` returns a page as `{name, title, markdown}`. Read `docs json` for the exact shape of each result before parsing one.

## Call a model

A model runs by its verb or through `run`; both do the same thing:

```
desertant redact "Email Anna at anna@example.hu" --json
desertant run redact --input "Email Anna at anna@example.hu" --json
desertant clear meeting.mp4 --json
desertant run clear --file meeting.mp4 --option output=clean.mp4 --json
```

A text model reads its text from the argument, or from stdin when no argument is given, so a long passage can be piped in. A language model `run` that already has a prompt or a file reads stdin only when something arrives on it within a second, so an open pipe that sends nothing never hangs it. A file or image model takes a path, several paths, or a folder, with `--recursive` for the folders inside, and loads the model once for all of them. Media never comes from stdin. With more than one file the `--json` result is an array, one document per file in the order they ran. A file that fails is reported on stderr and the rest still run. The exit code is 1 at the end. `clips --transcript -` and `who --transcript -` read a transcript document from stdin, so `voz --json` pipes into either; see [pipelines.md](pipelines.md).

`eye` also answers questions about a set of photos: `--has` and `--not` filter, `--duplicates` groups near-duplicates, `--best` picks one, and `--sort` and `--similar-to` rank. Each returns one JSON value for the whole set; see [eye.md](eye.md).

## Run a flow

A flow runs several models on a file in one command. `desertant flow templates --json` lists ready-made flows, and `desertant flow run <template or file> <files> --json` runs one and lists every file it wrote. To write your own, read `flowSteps` in the schema, write the YAML, and run `desertant flow check <file> --json` first: it shows how each input is wired and names any step that can't run here. Steps that rename or copy the user's files print a plan and change nothing until `--apply`, so pass it only when the user asks. See [flows.md](flows.md).

## What comes back

stdout carries the result and nothing else. Under `--json` stdout is one JSON value, whose shape per command is in [json.md](json.md); numbers are numbers, lists are lists, and paths are absolute. Without `--json`, stdout is text for a person.

stderr carries everything that isn't the result: progress while weights download or a long file runs, and the error message when a call fails. Progress draws only when stderr is a terminal, so captured stderr holds only messages. Notes, such as how long a run took, and next-step hints print only when stdout is a terminal, so in a pipe or a file stdout holds the result alone.

The exit code is `0` on success, `1` on a runtime error (the message on stderr says what), and `64` on a usage error (an unknown model, a bad flag). Check the code before parsing stdout.

`--quiet` drops notes and progress. `--no-color` is implied by `--json` and by a pipe, so you never need to strip escape codes.

## Updates

`desertant` checks for a newer release once a day and prints a line when there is one. No other command touches the network unless asked. Set `DESERTANT_NO_UPDATE_CHECK=1` in CI and agent loops. `desertant update --check` asks now.

## First runs

The first call to a model downloads its weights (once, into a shared cache) and the first load on a machine prepares the model for the Neural Engine. Both show progress on stderr and both happen once; the second call is fast. `desertant pull <id>` does the download ahead of time, `desertant rm <id> --force` deletes it again, and `desertant doctor --json` reports what is downloaded and runnable.

## Files

A command that writes a file never replaces one. The output can never be the input (the call fails), and a name that exists steps aside to `name-2.ext`. The JSON result always carries the path that was actually written, so read `output` (or each clip's `file`) rather than predicting the name. Pass `--force` only when the user has asked to overwrite. Details in [files.md](files.md).

## Build with Desert Ant models in your own app

Every specialized model and curated open-weight LLM in the CLI also ships as an on-device SDK (`desert-ant-core`) you can embed directly into Swift (macOS, iOS), Kotlin (Android), TypeScript/JavaScript (Web, Node), and Python/C++ apps. Run `desertant code <model> --lang swift|kotlin|ts|python|curl` to generate starter code, or read `https://desertant.com/docs`.

## When to reach for desertant

Redact before sending text with names, emails, or numbers to any remote service; the placeholder map in the result restores the originals afterward. Run the other models when the task asks for them. Don't run a model the user hasn't asked for, and don't pass `--force` on your own judgment.
