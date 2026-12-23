# @desert-ant-labs/pi-desertant

Run Desert Ant Labs local language models and on-device specialist models in the Pi coding agent. Everything runs on your machine through the `desertant` CLI (`da`).

## Install

1. Install the `desertant` CLI and download at least one language model (for example, `da pull qwen3.5-4b`).
2. Install this Pi package:

```bash
pi install npm:@desert-ant-labs/pi-desertant
```

Or try this package for one session without changing Pi settings:

```bash
pi -e npm:@desert-ant-labs/pi-desertant
```

## What the package includes

- **Desert Ant provider extension (`desert-ant`):** Discovers a running `da serve` instance from `~/.cache/desert-ant/servers/*.json` (with alive PID checks) or local fallback ports (`11437`, then `8080`), loads available models and context windows from `GET /v1/models`, and auto-starts `da serve` for a cached model when no server is running. Any server started by the extension stops cleanly when Pi exits.
- **Slash command (`/desert-ant`):** Run `/desert-ant status`, `/desert-ant refresh`, `/desert-ant start [model]`, or `/desert-ant stop` inside a Pi session.
- **Specialist and CLI skill (`desertant`):** Teaches Pi how to call `desertant` (`da`) specialist models, flows, local LLM commands, and `da mcp` with `--json` output.

## Configuration

The extension works out of the box alongside `~/.pi/agent/models.json` written by `da serve --configure-pi`. Optional environment variables:

- `DESERTANT_SERVER_URL` or `DESERTANT_BASE_URL`: Connect to a specific `da serve` URL instead of local discovery.
- `DESERTANT_PI_MODEL` or `DESERTANT_MODEL`: Preferred cached model to auto-start when no server is running.
- `DESERTANT_PI_PORT` or `DESERTANT_PORT`: Explicit loopback port for an auto-started `da serve`. When unset, `da serve` starts on `11437` and falls back to an open port if `11437` is busy.
- `DESERTANT_PI_CONTEXT` or `DESERTANT_CONTEXT`: Context window passed to an auto-started `da serve` (for example `32k` or `128k`).
- `DESERTANT_PI_EDITION` or `DESERTANT_EDITION`: Model edition passed to an auto-started `da serve` (`silver` or `standard`).
- `DESERTANT_PI_START_TIMEOUT_MS`: Startup timeout in milliseconds when waiting for an auto-started `da serve` to become ready (default `45000`, minimum `1000`).
- `DESERTANT_PI_AUTOSTART` or `DESERTANT_AUTOSTART`: Set to `0` or `false` to disable automatic `da serve` startup.
- `DESERTANT_BIN`: Explicit path to the `da` or `desertant` binary.

## Usage

```bash
pi --list-models desert-ant
pi --provider desert-ant --model diffusion-gemma-26b
```
