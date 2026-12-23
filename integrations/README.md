# Agent integrations

Adapters that connect coding agents to the `desertant` CLI (`da`). Install the CLI first (see the root README), then add the adapter for your agent.

## Claude Code

Install `claude/` as a plugin, or copy `claude/skills/desertant/` into a project's `.claude/skills/`. Claude loads the skill and calls `da ... --json` when a task needs an on-device model.

## Codex

Add the contents of `codex/AGENTS.md` to a project's `AGENTS.md`. Codex reads the instructions and runs `da` through its shell.

## Pi

Install the Pi package from npm or git:

```bash
pi install npm:@desert-ant-labs/pi-desertant
```

Or load the local folder during development:

```bash
pi -e ./integrations/pi
```

The Pi package bundles both the `desert-ant` local LLM provider extension (auto-discovering or auto-starting `da serve`, reading models and context windows from `/v1/models`, and coexisting cleanly with `da serve --configure-pi`) and the `desertant` CLI skill.

## Goose

Write the local `desert-ant` provider into Goose's `custom_providers` directory and start a session:

```bash
da serve qwen4-35b-a3b --configure-goose
GOOSE_PROVIDER=desert-ant GOOSE_MODEL=qwen4-35b-a3b goose session
```

`--configure-goose` writes `~/.config/goose/custom_providers/desert-ant.json` on macOS and Linux (`%APPDATA%\Block\goose\config\custom_providers\desert-ant.json` on Windows) without touching other providers.

## Any other agent

The CLI needs no custom adapter: `--json` output, stdin input, stable exit codes (0 success, 1 runtime error, 64 usage error), `da schema --json` as an introspectable catalog, and `da mcp` for stdio MCP access.
