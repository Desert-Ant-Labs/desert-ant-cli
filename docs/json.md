# JSON contracts

What every command writes to stdout under `--json`. Keys are stable within a major version; a new key may appear, an existing one won't change meaning or type. Numbers are JSON numbers, seconds are seconds, paths are absolute. Examples are real output.

## Discovery

`desertant models --json` prints an array, one entry per model that runs on this machine, A-Z by id. `--all` adds the rest of the catalog; `--group audio|text|vision` filters.

```json
[
  {
    "id": "emo",
    "name": "Emo",
    "tagline": "Faster than you can type.",
    "summary": "Multilingual on-device emoji suggestion.",
    "category": "Emoji suggestions",
    "group": "text",
    "lifecycle": "stable",
    "runtime": ["coreml", "litert"],
    "platforms": ["apple", "linux", "windows"],
    "ships": true,
    "runnableHere": true
  }
]
```

`group` is `audio`, `text`, or `vision`. `ships` is true when any SDK is live. `platforms` is where core's Swift SDK runs, from the manifest; `runnableHere` is whether this CLI runs the model on this machine.

`desertant search <query> --json` prints an array of `{id, name, tagline, summary}`.

`desertant home --json` prints the verbs that run on this machine, in the order the help lists them.

```json
[{"command": "emo", "input": "\"<text>\"", "does": "Suggest emoji for a line of text."}]
```

`desertant info <id> --json` prints one object, with everything in a `models` entry and these keys:

```json
{
  "languages": 22,
  "variants": [],
  "weightsRepo": "desert-ant-labs/emo",
  "weightsRevision": "v0.7.0",
  "weightsURL": "https://huggingface.co/desert-ant-labs/emo",
  "demo": "https://desertant.com/models/emo/",
  "sdks": {"swift": "Emo", "kotlin": "ai.desertant:emo", "js": "@desert-ant-labs/emo"},
  "runnableHere": true,
  "downloaded": true
}
```

`downloaded` is null when the model has no runner on this machine.

`desertant schema --json` prints the tool catalog.

```json
{
  "tool": "desertant",
  "version": "0.5.0",
  "coreVersion": "4.1.0",
  "invocation": "desertant <verb> <input> [--json]  |  desertant run <id> --input <text> | --file <path> [--option k=v]",
  "globalFlags": [{"flag": "--json", "help": "Print the result as JSON, for scripts and agents."}],
  "exitCodes": [{"code": 0, "meaning": "success"}, {"code": 1, "meaning": "runtime error, message on stderr"}, {"code": 64, "meaning": "usage error, message on stderr"}],
  "models": [
    {
      "id": "clips",
      "verb": "clips",
      "summary": "Short clips and highlights from talking video and audio: podcasts, interviews, meetings. On-device.",
      "input": "file",
      "runnableHere": true,
      "options": [{"name": "count", "help": "How many clips to look for. By default, Clips sizes the search to the recording."}]
    }
  ]
}
```

`input` is `text`, `file` (a recording), `image`, or `visual` (a photo or a video), or null when the model has no runner on this machine. Every `options[].name` is accepted by both the verb (`--count 3`) and `run` (`--option count=3`). Each entry also carries `emits` (the document kind its `--json` result is, or null) and `accepts` (`[{kind, option}]`): a command whose `emits` matches another's `accepts.kind` feeds it through that option, as a file or as `-` for stdin. See [pipelines.md](pipelines.md).

`flowSteps` lists every step type a flow file can use, as `{"type", "summary", "category", "model", "inputs", "outputs", "settings", "runsHere"}`, where `category` is `input`, `model`, `logic`, or `output`. Each input and output is `{"id", "type"}`, where `type` is `text`, `audio` (a video goes on an audio port too), `image`, or `any`. An input has `"list": true` when it takes a whole list and `"optional": true` when it may be left unwired, and an output has `"each": true` when it is a list the next step takes item by item. `settings` maps each setting to its default, or null where it has none. `flows` says how a flow file is written; [flows.md](flows.md) has the rest.

`desertant doctor --json` prints an object like this one.

```json
{
  "system": {
    "chip": "Apple M4 Max", "cpuCores": 16, "gpu": "Apple M4 Max", "gpuCores": 40,
    "totalMemoryBytes": 68719476736, "unifiedMemory": true,
    "os": "macOS 15.4", "arch": "arm64"
  },
  "backends": { "metal": true, "cuda": false, "vulkan": false, "cpu": true, "coreml": true, "ffmpeg": true },
  "disk": {
    "cachePath": "/Users/you/Library/Caches/desert-ant-models",
    "cacheUsedBytes": 1175608980, "freeDiskBytes": 412316860416
  },
  "llmReadiness": {
    "total": 8, "fits": 8, "tight": 0, "tooLarge": 0, "unavailable": 0,
    "downloaded": ["qwen3.5-4b"], "recommended": ["qwen3.5-9b"]
  },
  "downloaded": ["clear", "clips", "emo", "gist", "redact", "voz"],
  "runnable": ["clear", "clips", "emo", "gist", "redact"],
  "version": "1.0.0", "coreVersion": "7.0.0",
  "latest": "1.0.0", "updateAvailable": false, "updateCommand": "desertant update",
  "models": 19, "shipping": 18,
  "apiKey": true, "apiKeySource": "saved"
}
```

`system.gpuMemoryBytes` is the dedicated video memory of a discrete GPU, and is left out when the GPU shares system memory. `backends` says which compute backends this build and machine can use; `cuda` is true when the CUDA library sits beside the binary and an NVIDIA driver is present, and `ffmpeg` says whether ffmpeg is on PATH. On Linux and Windows, ffmpeg reads audio other than WAV, video, and images. `disk.lowDiskWarning` appears when the cache disk is nearly full. `llmReadiness` counts the curated language models by how they fit this machine's memory, the way `ramFit` does below. `unavailable` counts the models that are neither on disk nor published for download, and those models are left out of the other counts and of `recommended`. `apiKeySource` is `environment` when the key comes from `DAL_API_KEY` and `saved` when `desertant auth login` saved the key. `apiKeySource` is left out when no key is set, and `latest` is left out when GitHub couldn't be reached.

`desertant auth status --json` prints whether an API key is set, where from, and where `auth login` saves the key. `auth login --json` and `auth logout --json` print the same object after they run.

```json
{ "apiKey": true, "source": "saved", "path": "/Users/you/.config/desertant/api-key" }
```

## Weights

`desertant pull <id> --json` prints `{"model": "emo", "downloaded": true}`.

`desertant cache --json` prints `{"path", "source", "sizeBytes", "size", "downloaded": [ids], "llms": [...]}`; `desertant cache location [<path> | --default] --json` prints `{"path", "cacheRoot", "source", "freeDiskBytes", "freeDisk"}`; `--clean --force --json` returns `{"cleaned": true}`.

`desertant rm <id> --force --json` prints what it deleted. `files` lists each path relative to `cachePath` with its size, and a path ending in `/` is a folder deleted whole. `editions` is left out for a specialist. A model with no files in the cache prints `"removed": false` and an empty `files`. Without `--force`, `--json` refuses and exits 1.

```json
{
  "model": "gemma-4-e2b", "editions": ["silver"], "removed": true,
  "files": [
    {"path": "desert-ant-labs/gemma4-e2b/v0.2.1/ant/gemma4-e2b-silver.antk", "sizeBytes": 3752525824},
    {"path": "desert-ant-labs/gemma4-e2b/v0.2.1/tokenizer.json", "sizeBytes": 32155733},
    {"path": "desert-ant-labs/gemma4-e2b/v0.2.1/.dal-meta/manifest", "sizeBytes": 246},
    {"path": "desert-ant-labs/gemma4-e2b/v0.2.1/.dal-meta/stamps", "sizeBytes": 257}
  ],
  "freedBytes": 3784682060, "freed": "3.5GB",
  "cachePath": "/Users/you/Library/Caches/desert-ant-models"
}
```

`desertant update --check --json` prints `{"current", "latest", "updateAvailable", "installedVia", "updateCommand"}`.

## Models

`desertant emo "<text>" --json` prints an array, best first.

```json
[{"emoji": "💰", "confidence": 0.63}, {"emoji": "📅", "confidence": 0.20}]
```

`desertant redact "<text>" --json` prints the redacted text and every replacement.

```json
{
  "redacted": "Email [GIVEN_NAME_1] at [EMAIL_1]",
  "items": [
    {"label": "GIVEN_NAME", "original": "Anna", "placeholder": "[GIVEN_NAME_1]", "confidence": 1},
    {"label": "EMAIL", "original": "anna@example.hu", "placeholder": "[EMAIL_1]", "confidence": 1}
  ]
}
```

To restore originals in a reply, replace each `placeholder` with its `original`. Labels are the Redact SDK's: `GIVEN_NAME`, `SURNAME`, `EMAIL`, `PHONE`, `CREDIT_CARD`, `IP_ADDRESS`, `URL`, and the rest of that set.

`desertant gist "<text>" --json` prints an array of topics, best first.

```json
[{"slug": "finance", "name": "Personal Finance & Investing", "score": 0.98}]
```

`desertant tongue "<text>" --json` prints the language the text is written in.

```json
{
  "language": "de",
  "reliability": "confident",
  "tooCloseToCall": false,
  "candidates": [{"language": "de", "probability": 0.99}]
}
```

`language` is an ISO 639 code, and is left out when there was nothing to read. `reliability` is `confident`, `likely`, `tentative`, or `empty`, judged from the text's length and the lead over the runner-up rather than the probability alone. `tooCloseToCall` is true when the top two are within 0.12 of each other. Pass `--top 2` to see both.

`desertant toxic "<text>" --json` says whether a text is hateful, abusive, or threatening.

```json
{
  "toxic": true,
  "flags": ["hateful", "abusive"],
  "targets": ["nationalOrEthnicOrigin"],
  "scores": {"hateful": 0.73, "abusive": 0.98, "threat": 0.11, "race": 0.07, "religion": 0.04, "nationalOrEthnicOrigin": 0.92,
             "sexualOrientation": 0.02, "gender": 0.05, "disability": 0.01, "age": 0.01, "other": 0.06},
  "thresholds": {"hateful": 0.46, "abusive": 0.44, "threat": 0.35, "race": 0.53, "religion": 0.47, "nationalOrEthnicOrigin": 0.37,
                 "sexualOrientation": 0.39, "gender": 0.45, "disability": 0.34, "age": 0.5, "other": 0.21}
}
```

`toxic` is true when `hateful`, `abusive`, or `threat` reaches its threshold, and `flags` lists the ones that did. `targets` lists the groups a hateful text is about, highest score first: `race`, `religion`, `nationalOrEthnicOrigin`, `sexualOrientation`, `gender`, `disability`, `age`, or `other`. `scores` and `thresholds` hold all eleven, each from 0 to 1; the thresholds come with the model.

`tongue`, `toxic`, and `redact` add `notes` when a text falls outside what the model reads best: a language Toxic or Redact does not list, or a text Tongue can only guess at. The result still stands, and a note says how far to trust it. `notes` is left out when there is nothing to say. On a terminal, the same notes print under the result, and Emo and Gist print theirs too: a language Emo does not list, a long text for Emo, and a word or two for Gist.

A text that is empty or only spaces is an error, exit code 1, like no text at all.

`desertant title "<text>" --json` prints `{"title", "description"}`, on Apple silicon builds.

`desertant moderator <image> --json` prints the nudity score. On Linux and Windows, reading the image needs ffmpeg.

```json
{
  "input": "/work/photo.jpg",
  "nsfw": false,
  "score": 0.12,
  "threshold": 0.5,
  "policy": "standard",
  "quality": "accurate",
  "regions": {"nipples": 0.12, "genitals": 0.11, "buttocks": 0.06, "nude": 0.11, "sexAct": 0.05}
}
```

`score` is the highest region the policy counts, and `nsfw` is whether that score reaches `threshold`. Under `allow-topless` a bare chest alone does not count. Regions are decision scores from 0 to 1, not calibrated probabilities.

`desertant eye <photo> --json` prints what the photo is, its scores, and what is in it. On Linux and Windows, reading the photo needs ffmpeg.

```json
{
  "input": "trip/IMG_9641.HEIC",
  "model": "eye@v1.1.0",
  "width": 4032,
  "height": 3024,
  "kind": "photo",
  "scores": {"aesthetic": 0.71, "keeper": 0.0, "cover": 0.70},
  "sharpness": 1.0,
  "tags": {"cloud": 0.84, "hiking": 0.86, "mountain": 0.93, "people": 0.97, "photo": 0.99, "sharp": 1.0, "sky": 0.98},
  "faces": [{"box": {"x0": 0.24, "y0": 0.46, "x1": 0.25, "y1": 0.47}, "confidence": 0.41, "quality": 0.61,
             "pose": {"yaw": 5.3, "pitch": -1.9, "roll": -7.9},
             "tags": {"eyes_closed": 0.48, "happy": 0, "looking_at_camera": 0, "looking_away": 0.57, "smiling": 0.45, "surprised": 0}}],
  "people": [{"label": "person", "confidence": 0.45, "box": {"x0": 0.23, "y0": 0.44, "x1": 0.29, "y1": 0.54}}],
  "pets": []
}
```

`tags` holds every tag at or above the cutoff (0.5, or 0.9 under `--strict`), so a tag that is missing scored below it; `--all-tags` holds every confidence. `kind` is the most likely photo type. `scores` are percentiles from 0 to 1 against Eye's calibration set. Boxes are fractions of the upright image, from 0 to 1, measured from the top left. `rotation` (90, 180, or 270) appears when the photo is turned clockwise by that much. `crop` appears with `--crop`: `{"aspect": "1:1", "box": {...}, "file": "/work/IMG_0056_crop.jpeg"}`. `embedding` (512 numbers) appears with `--embedding`. A part left out with `--parts` leaves its keys out.

`desertant eye <video> --json` prints the frames, the thumbnail, and the tags that hold.

```json
{
  "input": "/work/launch.mp4",
  "durationSec": 81.4,
  "every": 1,
  "kind": "screenshot",
  "tags": {"keeper": 0.63, "reference": 1, "screenshot": 0.62, "sharp": 1},
  "thumbnail": {"time": 7.5, "cover": 0.97, "crop": null, "file": "/work/launch_thumbnail.jpg"},
  "frames": [{"input": "/work/launch.mp4", "time": 0.5, "kind": "screenshot", "tags": {"reference": 0.91}}]
}
```

`tags` maps each tag to the share of frames it holds in. `frames` holds one photo document per frame, each with its `time`. With `--has` or `--not`, `matches` lists the stretches where every frame matches, as `[{"start", "end"}]` in seconds.

With `--has` or `--not` and several photos, the result is an array of the photo documents that match. The questions return their own shapes:

- `--duplicates`: `{"photos": 15, "groups": [{"keep": "trip/IMG_3615.HEIC", "others": ["trip/IMG_3619.HEIC"]}]}`.
- `--best`: `{"best": "burst/IMG_0146.jpg", "photos": 5}`.
- `--sort` and `--similar-to`: an array of `{"input", "score"}`, highest first.

`desertant face <photo> --json` prints the faces in the photo. On Linux and Windows, reading the photo needs ffmpeg.

```json
{
  "input": "/work/IMG_0412.jpg",
  "faces": [{"box": {"x0": 0.23, "y0": 0.22, "x1": 0.46, "y1": 0.59}, "confidence": 0.76,
             "landmarks": [{"x": 0.30, "y": 0.38}, {"x": 0.40, "y": 0.38}, {"x": 0.35, "y": 0.46}, {"x": 0.31, "y": 0.52}, {"x": 0.39, "y": 0.52}]}]
}
```

Boxes and landmarks are fractions of the upright image, from 0 to 1, measured from the top left. `landmarks` are the left eye, the right eye, the nose tip, and the left and right mouth corners. `confidence` is the detector's, and faces below 0.35 are left out; `--min-confidence` moves that line. `faceprint` (128 numbers) appears with `--faceprints`.

With several photos or a folder, the questions return their own shapes:

- `--people`: `{"photos": 120, "faces": 310, "people": [{"person": 1, "photos": ["/work/IMG_0412.jpg"], "faces": [{"input": "/work/IMG_0412.jpg", "box": {...}, "confidence": 0.76}]}]}`, the most photographed person first. A person is listed once they are in two photos or more.
- `--find <photo>`: an array of `{"input", "score"}`, the photos of the person in that photo, most alike first. `score` is the cosine similarity, and a photo counts at 0.41, or at 0.51 under `--strict`.

`voz`, `uhm`, `ear`, `groove`, `who`, `clear`, `clips`, `moderator`, `eye`, and `face` take several paths, or a folder, and `--recursive` looks inside its folders. One path returns the document below. Several paths or a folder return an array of those documents, in the order the files ran, each with its `input`. A file the model does not read is skipped, with a note on stderr. A file that fails is left out, with its message on stderr, and the exit code is 1 once the rest have run. `--output`, `--transcript`, and `--format` name one file's document, so a batch refuses them. desertant writes each output beside its input, and a second run of `clear` on the same folder also enhances the `talk_clear.mp4` files the first run wrote.

`desertant voz <file> --json` prints the transcript document. `clips --transcript` reads this file as is.

```json
{
  "input": "/work/talk.mp4",
  "text": "We build small models that run on the device. ...",
  "durationSec": 2880.0,
  "loadSec": 1.1,
  "processingSec": 9.7,
  "words": [{"start": 0.0, "end": 0.32, "text": "We"}],
  "sentences": [{"start": 0.0, "end": 5.27, "text": "We build small models that run on the device."}],
  "captions": [{"start": 0.0, "end": 2.6, "text": "We build small models
that run on the device."}],
  "files": {"srt": "/work/talk.srt"}
}
```

`captions` are the cues SRT and VTT are written from (a newline inside `text` is a line break). `files` maps each extension written to its path, empty when none was.

With `--speakers`, each sentence carries `speaker`, numbered from 0 in the order the speakers first speak, and a sentence two people share is split where the speaker changes. The document adds `speakers` and `turns`, as `who` writes them below.


`desertant uhm <file> --json` prints the filler words, in order.

```json
{
  "input": "/work/talk.mp4",
  "durationSec": 2880.0,
  "fillers": [{"start": 4.21, "end": 4.52, "durationSec": 0.31, "type": "um", "confidence": 0.94}]
}
```

`type` is `uh`, `um`, `hmm`, `and`, or `other` on macOS. On Linux and Windows, Uhm finds each span but not which filler it is, and `type` is left out.

`desertant ear <file> --json` prints the language spoken.

```json
{
  "input": "/work/talk.mp4",
  "language": "en",
  "confidence": 0.99,
  "candidates": [{"language": "en", "probability": 0.99}]
}
```

`language` is an ISO code, or null when there was nothing to listen to. Candidates under 0.01 are left out.

`desertant groove <file> --json` prints the beats, bars, tempo, sections, drum hits, and energy of a song.

```json
{
  "input": "/work/song.mp3",
  "durationSec": 149.966,
  "processingSec": 0.9,
  "tempo": 116.01,
  "beatsPerBar": 4,
  "timeSignature": "4/4",
  "barCount": 72,
  "beatCount": 290,
  "sections": [{"start": 0.0, "end": 82.766, "label": "A", "group": 0, "energy": 0.521, "change": 1.0}],
  "drums": {
    "kick": {"count": 358, "perBar": 4.8, "onBeats": [1, 2, 3, 4]},
    "snare": {"count": 196, "perBar": 2.6, "onBeats": [2, 4]},
    "hihat": {"count": 693, "perBar": 9.4, "onBeats": [1, 2, 3, 4]}
  },
  "energy": {"mean": 0.52, "peakSec": 131.2, "rate": 1, "overall": [0.41, 0.48], "low": [0.5, 0.52], "mid": [0.38, 0.44], "high": [0.3, 0.35]},
  "bars": [1.042, 3.113],
  "beats": [{"time": 1.042, "bar": 1, "beat": 1, "strength": 1.0}],
  "hits": [{"time": 1.04, "kind": "kick", "strength": 0.97}]
}
```

`tempo` is in beats per minute. `timeSignature` is `beatsPerBar` over 4: Groove counts beats, not note values. `bars` holds the time of each bar's first beat, and `barCount` counts them. A beat in bar 0 comes before the first downbeat. A bar can be shorter or longer where Groove realigns the bars after a missed or extra beat. Every time is in seconds from the start of the file.

`sections` cover the whole song, in order. Groove doesn't name a section verse or chorus. Sections that sound like the same part of the song share a `label` (A, B, C) and a `group`. `change` is how much the music changes where the section starts, from 0 to 1, and `energy` is the section's mean loudness, from 0 to 1.

`drums` counts each drum's hits: `perBar` is the hits per bar, and `onBeats` lists the beats of the bar the drum hits in at least half the bars. `hits` lists every kick, snare, and hi-hat hit in time order, with `kind` set to `kick`, `snare`, or `hihat`.

`energy` holds four loudness curves, each scaled from 0 to 1 over the song: `overall`, `low` (bass and kick, under 250Hz), `mid` (250Hz to 4kHz), and `high` (cymbals and brightness, over 4kHz). `rate` is the values per second in each curve, 1 by default; `--energy-rate 50` gives every frame Groove measures. `peakSec` is the time of the loudest moment.

`--tempo 120` and `--beats-per-bar 3` pass what you already know about the song. Groove halves or doubles the beats it finds to match the tempo, and decodes bars of that length.

`desertant who <file> --json` prints who spoke when.

```json
{
  "input": "/work/interview.mp4",
  "durationSec": 45.891,
  "loadSec": 0.17,
  "processingSec": 0.04,
  "speakerCount": 2,
  "speakers": [
    {"speaker": 0, "name": "Speaker 1", "seconds": 28.27, "share": 0.616, "turns": 4},
    {"speaker": 1, "name": "Speaker 2", "seconds": 11.84, "share": 0.258, "turns": 3}
  ],
  "turns": [{"start": 0.0, "end": 4.92, "speaker": 0}, {"start": 5.56, "end": 10.88, "speaker": 1}],
  "files": {}
}
```

Speakers are numbered from 0 in the order they first speak, and `speakers` lists the most heard first. `name` is from `--names`, else `Speaker 1` and on. `share` is the speaker's time against the whole recording. `turns` are joined across pauses up to `--join` seconds (1 by default) and sorted by start; turns of two speakers can overlap. With `--transcript`, `lines` lists the transcript as `[{"start", "end", "speaker", "text"}]`. `files` maps the format written with `-o` to its path.

`desertant clear <file> --json` prints the path of the enhanced file.

```json
{
  "input": "/work/talk.mp4",
  "output": "/work/talk_clear.mp4",
  "durationSec": 2880.0,
  "processingSec": 17.1
}
```

`output` is the path actually written, which may have stepped aside to `talk_clear-2.mp4`.

`desertant clips <file> --json` prints the report.

```json
{
  "input": "/work/talk.mp4",
  "sentences": 212,
  "materialSec": 2880.0,
  "transcribeSec": 9.7,
  "selectSec": 1.1,
  "cutSec": 3.4,
  "clips": [
    {
      "id": 1,
      "start": 614.2,
      "end": 641.8,
      "durationSec": 27.6,
      "score": 0.85,
      "text": "The sentence or run of sentences the clip covers.",
      "file": "/work/talk_clip-1.mp4"
    }
  ]
}
```

Clips come back best first. `file` is left out under `--select-only`. `transcript` is the transcript file that was used, and is left out when Voz transcribed. With `--captions srt`, `captions` on each clip is the .srt file beside it. `notes` lists what changed from what was asked, such as captions written as .srt for a recording with no picture, and is left out when nothing did.

## Language models

`desertant run <model> "prompt" --json` prints one object for the reply.

```json
{
  "model": "qwen3.5-4b", "displayName": "Qwen3.5 4B", "edition": "Desert Ant Silver", "backend": "Metal",
  "text": "Memory-mapped files let the kernel page weights in on demand.",
  "promptTokens": 31, "generatedTokens": 128,
  "ttftMs": 48.2, "promptTokPerSec": 1953.8, "decodeTokPerSec": 123.3,
  "dirtyMemoryBytes": 441450496,
  "speculative": true, "stopped": true
}
```

`edition` is `Desert Ant Silver` or `Desert Ant`. `text` holds the JSON itself under `--json-schema`. The model's reasoning stays in `text`, inside `<think>` tags, when stdout is a terminal or you pass `--think`, and `--hide-think` and `--no-think` always leave it out. `stopped` is true when the model ended the reply, and false when `--max-tokens` cut it off. `dirtyMemoryBytes` is the process's memory footprint after the run: `phys_footprint` on macOS, resident memory on Linux. A diffusion model such as `diffusion-gemma-26b` adds `tokensPerForward`, `denoisingSteps`, and `canvasesCompleted`.

`desertant bench <model> --json` prints the averages over `--runs`, and each run in `samples`.

```json
{
  "model": "qwen3.5-4b", "displayName": "Qwen3.5 4B", "edition": "Desert Ant Silver", "backend": "Metal",
  "hardware": "Apple M4 Max  ·  64GB  ·  Metal",
  "system": { "chip": "Apple M4 Max", "cpuCores": 16, "gpu": "Apple M4 Max", "gpuCores": 40, "totalMemoryBytes": 68719476736, "unifiedMemory": true, "os": "macOS 15.4", "arch": "arm64", "software": "Desert Ant SDK 7.0.0" },
  "weightPath": "/Users/you/Library/Caches/desert-ant-models/qwen3.5-4b-silver.antk",
  "weightFileBytes": 2147483648,
  "promptTokens": 512, "genTokens": 128, "runs": 1, "speculative": true,
  "ppTokPerSec": 1953.8, "tgTokPerSec": 123.3, "ttftMs": 262.1,
  "peakDirtyMemoryBytes": 441450496,
  "samples": [
    { "run": 1, "promptTokPerSec": 1953.8, "genTokPerSec": 123.3, "ttftMs": 262.1, "dirtyMemoryBytes": 441450496 }
  ]
}
```

`ppTokPerSec` is how fast the model reads the prompt, `tgTokPerSec` how fast it writes, and `ttftMs` the time to the first token after a `promptTokens` prompt. `speculative` says whether speculative decoding ran, and `--no-spec` turns it off.

`desertant info <model> --json` describes a language model and whether it fits this machine.

```json
{
  "id": "qwen3.5-4b", "name": "Qwen3.5 4B", "summary": "Fast 4B model for quick answers and code.",
  "category": "language-model", "group": "llm",
  "edition": "Desert Ant Silver",
  "editions": [
    { "edition": "Desert Ant Silver", "path": "/Users/you/Library/Caches/desert-ant-models/qwen3.5-4b-silver.antk", "sizeBytes": 2147483648, "ramFit": "fits" }
  ],
  "aliases": ["qwen35-4b", "qwen35"],
  "approximateDownloadBytes": 2161426432, "estimatedMemoryBytes": 2600000000,
  "downloadable": true, "ramFit": "fits", "backend": "Metal",
  "machineMemoryBytes": 68719476736, "freeDiskBytes": 412316860416,
  "diskFit": "downloaded", "runnableHere": true,
  "swiftSnippet": "import LLM\n\nlet llm = try await LLM.load(.qwen35_4B)"
}
```

`edition` is the edition the card describes: `Desert Ant Silver`, or `Desert Ant` with `--standard` or `--edition standard`. `localPath`, `approximateDownloadBytes`, `downloadable`, `diskFit`, and `swiftSnippet` describe that edition. `editions` lists the editions on disk, and `tokenizerPath` appears when the tokenizer sits beside the weights. `ramFit` comes from the check desert-ant-core runs when it loads the model: `fits`, `tight` when the model fits a discrete GPU only at a smaller context than the default, or `too large`. `diskFit` is `downloaded`, `ok` when the download fits on disk, `insufficient` when it doesn't, or `unknown`. `compatibilityReason` says why the model can't run on this machine, or why it runs at a smaller context, and is left out when it fits.

In `desertant models --json`, a language model's row has `group` set to `llm` and adds `edition`, `editions`, `sizeBytes`, `localPath`, `silverPath`, `standardPath`, `ramFit`, `compatibility`, and `downloadable`. The paths are left out for editions that aren't on disk. `downloadable` is true when `desertant pull` can download the model with no edition named.

## Flows

`desertant flow run <flow> [files] --json` prints what the run did, step by step.

```json
{
  "flow": "notes.flow",
  "title": "Echo",
  "inputs": [],
  "steps": [
    {"id": "text", "type": "text", "status": "done", "ms": 1},
    {"id": "view", "type": "view", "status": "done", "ms": 0}
  ],
  "outputs": {"view": "Hello there."},
  "files": []
}
```

`status` is `done`, `skipped` when an input the step needs brought nothing, or `failed`, with the message in `note`. A step that ran on a list notes how many items failed. `outputs` holds what each view and table step shows, by step id. A value is text, a number, or a bool, a record is an object, and a list is an array with `null` where a branch skipped an item. A media value is an object naming its kind: `{"audio": "/work/talk.wav"}`, or `video`, `image`, or `file`. `files` lists every file the run wrote. When the flow runs once per input, the result is an array of these, in input order.

`desertant flow check <flow> --json` prints the steps and how they connect.

```json
{
  "flow": "notes.flow",
  "title": "Echo",
  "runnable": true,
  "steps": [
    {"id": "text", "type": "text", "uses": {}, "implied": []},
    {"id": "view", "type": "view", "uses": {"value": "text.text"}, "implied": ["value"]}
  ],
  "problems": []
}
```

`uses` maps each input to the output it reads. `implied` lists the inputs desertant wired because the file left them out. `problem` on a step and `problems` say why the flow can't run here; the exit code is then 1.

`desertant flow templates --json` prints `[{"name", "title", "summary", "steps", "runsHere"}]`, where `steps` lists the step types in order. `flow show <template> --json` is `{"name", "yaml"}`, and `flow new <template> --json` is `{"template", "file"}`.

## Errors

A command that fails before it has a result writes nothing to stdout. Four commands report a result and still exit `1`: `flow check` when the flow can't run here, `flow run` when a step failed, a run on several files when one of them failed, and a language model `run` whose answer is empty because the model spent every token thinking (raise `--max-tokens` or pass `--no-think`). Under `--json`, that result is on stdout, as described above. The message is on stderr, prefixed `Error:`, and the exit code is `1` for a runtime error or `64` for a usage error.
