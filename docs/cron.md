# Scheduled local tasks (cron)

Run recurring or one-shot prompts on your own machine with `da cron`, `/cron` in `da chat`, or the Cron modal in Web Chat. Nothing leaves the device, and every run writes a standard JSONL chat transcript so you can inspect or continue it from `da chat --resume`, Web Chat, or external harnesses.

```sh
da cron add "daily at 09:00" "Summarize git commits from the last 24 hours" --dir .
da cron add "every 30m" "Check notes for open TODOs" --name "TODO check"
da cron add "in 15m" "Review README.md opening for clarity" --dir .
da cron list
da cron run job_a1b2c3
da cron cancel job_a1b2c3
da cron rm job_a1b2c3
```

## Schedule formats

Pass either a standard 5-field cron expression (`minute hour dom month dow`) or a plain phrase:

| Input | Normalized | Meaning |
| --- | --- | --- |
| `every 15m` | `*/15 * * * *` | Every 15 minutes |
| `hourly` or `@hourly` | `0 * * * *` | Every hour on the hour |
| `every 2h` | `0 */2 * * *` | Every 2 hours |
| `daily at 09:00` | `0 9 * * *` | Every day at 09:00 local time |
| `weekdays at 09:00` or `@weekdays` | `0 9 * * 1-5` | Monday through Friday at 09:00 |
| `every friday at 5pm` | `0 17 * * 5` | Fridays at 17:00 |
| `in 10m` / `in 2h` | `once` | One-shot run after a relative delay |
| `at 14:30` | `once` | One-shot run at the next 14:30 local time |
| `0 9 * * 1-5` | `0 9 * * 1-5` | Standard 5-field cron (`*`, `*/n`, `a-b`, `a,b`, `mon..sun`, `jan..dec`) |

One-shot tasks disable themselves automatically after running.

## Commands

- `da cron` / `da cron list [--json]`: list saved schedules, active running state, next fire time, and last run summary.
- `da cron add <schedule> <prompt> [--name ...] [--model ...] [--edition silver|standard] [--dir ...] [--writable] [--no-tools] [--json]`: create a schedule and register the OS ticker.
- `da cron run <id|name> [--server <url>] [--json]`: run a schedule immediately.
- `da cron pause <id|name>` / `da cron resume <id|name>`: pause or resume without deleting.
- `da cron cancel <id|name> [--remove]`: cancel an active run immediately (in-process or via `SIGTERM`), or pause if idle.
- `da cron rm <id|name>`: cancel if active and delete the schedule.
- `da cron logs <id|name> [--limit 10] [--json]`: show recent runs, durations, summaries, and transcript paths.

## Terminal chat and Web Chat

Inside `da chat`, run `/cron` (or `/schedule`) without leaving your session:

- `/cron` or `/cron list`: show all schedules and live status.
- `/cron add "daily at 09:00" Summarize git changes`: create a schedule using your active model and working folder.
- `/cron run <id>`, `/cron pause <id>`, `/cron resume <id>`, `/cron cancel <id>`, `/cron rm <id>`, `/cron logs <id>`.

Inside Web Chat (`da serve`), click **Cron** in the top toolbar or type `/cron`:

- Pick a preset (`Every 15m`, `Hourly`, `Daily 9am`, `Weekdays 9am`, `In 10m`) or enter any cron expression.
- Trigger **Run now**, click **Cancel** while a task is running, **Pause** / **Resume**, **Delete**, or expand the latest run output right in the modal.
- While `da serve` is open, a built-in 15-second ticker runs due tasks directly against the already-loaded model with zero cold start.

## Safety, OS scheduling, and transcripts

- **Read-only by default:** unattended scheduled tasks open the working folder read-only and never block on interactive approval prompts. Pass `--writable` only when you explicitly want a task to write files.
- **No extra daemon required:** when at least one schedule is enabled, `da cron` registers a 1-minute OS trigger (`launchd` LaunchAgent `com.desertant.cron` on macOS, user `crontab` on Linux, or `schtasks` `DesertAntCron` on Windows) that calls `da cron tick`. When the last enabled schedule is paused or removed, the OS trigger is cleaned up automatically.
- **Shared model and deduplication:** before loading weights, a scheduled run checks for a running `da serve` instance to share the loaded model, and writes `~/.cache/desert-ant/cron/active/<id>.json` with its PID so `da serve` and the OS scheduler never double-run the same task.
- **Files and transcript integration:** schedules are stored in `~/.config/desertant/schedules.json`, run logs in `~/.cache/desert-ant/cron/runs/<id>.jsonl`, and full JSONL conversation transcripts in `~/.cache/desert-ant/sessions/` named `[Cron] <name>`. `da doctor --json` reports `schedulesFile` and `cronActiveDir`, and `da chat --list-commands --json` includes `/cron`.
