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

`da chat --dir <folder>` and `da run --dir <folder>` load Desert Ant Scout in-process on demand whenever your machine has enough free memory headroom above the main model. No separate server or port is required.

1. Pre-download Desert Ant Scout (optional; `da init` downloads it automatically when you configure a working folder on a machine with headroom, and `da chat --dir` fetches it once in the background):

```bash
da pull ant-scout
```

2. Start a folder session with your main model:

```bash
da chat qwen4-35b-a3b --dir ~/Notes
```

Inside chat, run `/scout` to inspect status or `/scout off` to unload Scout. Pass `--no-scout` or set `DESERTANT_NO_SCOUT=1` to keep Scout off.

### Optional shared server

To share one Desert Ant Scout process across multiple terminal sessions, start `da serve` and point `da` at it:

```bash
da serve ant-scout --port 18438 --context 32768 --no-open --no-ui --no-dir
DESERTANT_HELPER_URL=http://127.0.0.1:18438 DESERTANT_CRITIC_URL=http://127.0.0.1:18438 da chat --dir ~/Notes
```

## Files

`ant/ant-scout.antk` is verified by SHA-256 by the Desert Ant CLI on download.

| File | Role | Size | SHA-256 |
| --- | --- | ---: | --- |
| `ant/ant-scout.antk` | Compiled 4-bit NL4 runtime weights | 1.10GB | `69960900e6ec247aff8d86a9faad97de8965a9c257b82a7efd6ff7f473e084ac` |
| `tokenizer.json` | Tokenizer | 20.0MB | `a5cd9732badce41de57e6efce8302930ded1c1188c5f81feb2bd6c24c4a1941f` |
| `tokenizer_config.json` | Tokenizer configuration | 1.5KB | `f6fdf337c2c5f4ed8190168a772c83f5c9364d225abae63223fde372e3cfb71f` |

## Benchmarks

Evaluated on 960 held-out examples across 32 languages and 9 script families covering tool-output condensation, edit-anchor recovery, independent check auditing (50/50 clean vs defect balance), handover notes, and task planning:

| Model | Condensation (192) | Edit recovery (192) | Check audit (192) | Handover (192) | Tasking (192) | Overall (960) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Desert Ant Scout (1.10GB, 4-bit NL4)** | **99.5%** | **99.5%** | **100.0%** | **100.0%** | **100.0%** | **99.8%** |
| Qwen3.5-4B (base) | 31.2% | 49.5% | 51.6% | 0.0% | 9.9% | 28.4% |
| Qwen3.5-2B (base) | 28.1% | 21.9% | 53.1% | 0.0% | 0.0% | 20.6% |

End-to-end pass rates when paired with the Desert Ant CLI (Ant Stride) on Multilingual Public Docs (60 tasks, Standard 4-bit primary models, plain decoding):

| Model and context | Bare model | Goose | Ant Stride + Desert Ant Scout |
| --- | ---: | ---: | ---: |
| Muse Glimmer 1.5 (128K) | 55/60 (91.7%) | 49/60 (81.7%) | **57/60 (95.0%)** |
| Muse Glimmer 1.5 (32K) | 52/60 (86.7%) | 53/60 (88.3%) | **59/60 (98.3%)** |
| Qwen4 35B-A3B (128K) | 41/60 (68.3%) | 47/60 (78.3%) | **55/60 (91.7%)** |
| Inkling-2-Mini (128K) | 40/60 (66.7%) | 36/60 (60.0%) | **57/60 (95.0%)** |

## Speed and memory

Measured on a 32GB Mac mini M6 with `da serve` at 32K context (plain 4-bit NL4 decode):

| Metric | Value |
| --- | ---: |
| Weight file size | 1.10GB |
| Decode speed (Mac mini M6, 32GB, 32K context) | 199.6 tok/s |
| Default serving context | 32,768 tokens |
| Maximum native context | 262,144 tokens |

## Limits

Desert Ant Scout is a narrow companion model for the Desert Ant CLI, not a general chat or primary reasoning model. Use Desert Ant Scout to condense tool outputs, resolve edit anchors, and run independent check audits alongside a larger local model such as Muse Glimmer 1.5, Qwen4 35B-A3B, or Inkling-2-Mini.

Desert Ant Scout runs through the Desert Ant CLI (`desertant` / `da`) and does not ship an Android, iOS, or JavaScript SDK wrapper.

## License

Apache-2.0. Fine-tuned by Desert Ant Labs and converted to 4-bit NL4 `.antk` weights from [Qwen/Qwen3.5-2B](https://huggingface.co/Qwen/Qwen3.5-2B) by the Qwen Team, Alibaba Cloud (Apache-2.0).
