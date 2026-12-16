# DiffusionGemma

Chat with and run DiffusionGemma 26B, a language model that writes each reply in blocks of tokens instead of one token at a time.

```sh
da chat diffusion-gemma-26b
da run diffusion-gemma-26b "Write quicksort in Swift"
da serve diffusion-gemma-26b --open
```

The model id is `diffusion-gemma-26b`. Silver downloads 11.37GB and needs 16GB of memory; Standard (`--standard`) downloads 14.23GB and needs 24GB. DiffusionGemma uses the Apache-2.0 license.

## Settings

| Flag | Default | Values | Effect |
| --- | --- | --- | --- |
| `--canvas-length` | 256 | 64, 128, 256 | Tokens per block. Use 64 or 128 for short replies. |
| `--entropy-bound` | 0.1 | above 0 | Higher is faster, lower is higher quality. |
| `--max-steps` | 48 | 1 or more | Most passes per block. |

`chat` and `bench` take the same flags. `--think` turns on thinking.

On a terminal, `da chat` and `da run` show each block as it fills in. `--no-live-canvas` turns that off.

## Chat commands

- `/preset fast`: 256-token blocks, entropy bound 0.25, 24 steps.
- `/preset balanced`: 128-token blocks, entropy bound 0.10, 48 steps.
- `/preset quality`: 64-token blocks, entropy bound 0.04, 64 steps.
- `/canvas 64|128|256`, `/entropy <value>`, and `/steps <n>` set one value.

## Limits

- DiffusionGemma needs at least 16GB of memory, so it runs on desktops and servers.
- On the CPU, DiffusionGemma runs much slower than on a GPU.
- A short reply still fills a whole block. Use `--canvas-length 64` for short answers.

## SDK

To run DiffusionGemma from your own app, see the [DiffusionGemma guide in desert-ant-core](https://github.com/Desert-Ant-Labs/desert-ant-core/blob/v7.0.1/docs/diffusion.md).
