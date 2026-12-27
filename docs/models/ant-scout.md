---
license: apache-2.0
language:
  - multilingual
base_model: Qwen/Qwen3.5-2B
tags:
  - desert-ant-labs
  - antk
  - on-device
  - cli
---

# Desert Ant Scout

Compact 2B-class local companion model for the Desert Ant CLI (`ant-scout`).

Desert Ant Scout runs beside a primary local model in the Desert Ant CLI on Apple silicon, NVIDIA CUDA, Vulkan, and CPU across coding, documents, spreadsheets, data analysis, and multi-step workspace tasks. Desert Ant Scout condenses noisy tool output before it fills the main context window, repairs exact edit anchors when a file edit drifts, and audits finished workspace changes against rules and requirements.

| | |
| --- | --- |
| **Platforms** | macOS, Linux, Windows |
| **Inputs** | Text (multilingual) |
| **Base model** | [Qwen/Qwen3.5-2B](https://huggingface.co/Qwen/Qwen3.5-2B) (Apache-2.0) |
| **Weights** | [v0.1.0](https://huggingface.co/desert-ant-labs/ant-scout/tree/v0.1.0) |
| **Size** | 1.10GB (`.antk`, 4-bit NL4) |
| **Status** | Beta |

## Install

Install the Desert Ant CLI on macOS or Linux:

```bash
curl -fsSL https://desertant.com/install.sh | sh
```

On Windows, from PowerShell:

```shell
irm https://desertant.com/install.ps1 | iex
```

## Quickstart

1. Download Desert Ant Scout:

```bash
da pull ant-scout
```

2. Start Desert Ant Scout as a local helper server:

```bash
da serve ant-scout --port 18438 --context 32768 --no-open --no-ui --no-dir
```

3. Point `da` at the helper when running your main model:

```bash
DESERTANT_HELPER_URL=http://127.0.0.1:18438 DESERTANT_CRITIC_URL=http://127.0.0.1:18438 da chat
```

## Files

Every file below is verified by SHA-256 by the Desert Ant CLI on download.

| File | Role | Size | SHA-256 |
| --- | --- | ---: | --- |
| `ant/ant-scout.antk` | Compiled 4-bit NL4 runtime weights | 1.10GB | `69960900e6ec247aff8d86a9faad97de8965a9c257b82a7efd6ff7f473e084ac` |
| `tokenizer.json` | Tokenizer | 20.0MB | `a5cd9732badce41de57e6efce8302930ded1c1188c5f81feb2bd6c24c4a1941f` |
| `tokenizer_config.json` | Tokenizer configuration | 1.5KB | `f6fdf337c2c5f4ed8190168a772c83f5c9364d225abae63223fde372e3cfb71f` |

## Speed and memory

Measured on a 32GB Mac mini M6 with `da serve` at 32K context (plain 4-bit NL4 decode):

| Metric | Value |
| --- | ---: |
| Weight file size | 1.10GB |
| Decode speed (Mac mini M6, 32GB) | 200.1 tokens/s |
| Default serving context | 32,768 tokens |
| Maximum native context | 262,144 tokens |

## Limits

Desert Ant Scout is a narrow companion model for the Desert Ant CLI, not a general chat or primary reasoning model. Use Desert Ant Scout to condense tool outputs, resolve edit anchors, and run independent check audits alongside a larger local model such as Muse Glimmer 1.5, Qwen4 35B-A3B, or Inkling-2-Mini.

Desert Ant Scout runs through the Desert Ant CLI (`desertant` / `da`) and does not ship an Android, iOS, or JavaScript SDK wrapper.

## License

Apache-2.0. Derived from [Qwen/Qwen3.5-2B](https://huggingface.co/Qwen/Qwen3.5-2B) (Apache-2.0).
