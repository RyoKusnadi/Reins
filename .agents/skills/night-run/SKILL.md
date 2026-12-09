---
name: night-run
description: Plain-code overnight scheduler, usage gauge with 5-hour/weekly reserve cutoffs, scheduled Gardener, and morning brief (+ optional MP4 video).
---

# Night Run

Runs approved Reins jobs overnight in bounded waves, stops before the weekly or 5-hour quota reserve runs out, audits lessons and area grades with the Gardener, and writes the morning brief (plus short MP4 video when `ffmpeg` is available).

## Tools

- **Usage gauge (`usage-gauge`):**
  - `.agents/skills/night-run/usage-gauge [--repo <main>] [--quota-file <json>] [--check-headroom --strict] [--weekly-reserve 20] [--five-hour-reserve 10] [--context-window 200000] [--json]`
  - Scans `.reins/runtime/*/usage.jsonl`, `.reins/runtime/*/tries/*/usage.jsonl`, and `.reins/state/*.json` for per-job, per-helper, per-tool tokens, context `memory %` (`sharp` / `wrap-up` / `foggy`), cache `reuse %`, and reuse-drop alarms. Reads `agy usage --json` (taking `min` across model groups) and fails closed on `--strict` when quota is unreadable or at/below reserve.
- **Gardener (`gardener`):**
  - `.agents/skills/night-run/gardener [--repo <main>] [--stale-days 30] [--today YYYY-MM-DD] [--check-agents] [--render-plist] [--json]`
  - Audits `memory/lessons.md` for stale entries and repeat `[tag:...]` escalations, grades areas `A`–`D`, checks `AGENTS.md <= 100` lines + referenced folder paths, and writes `memory/gardener.md`.
- **Morning brief (`morning-brief`):**
  - `.agents/skills/night-run/morning-brief [--repo <main>] [--date YYYY-MM-DD] [--since YYYY-MM-DD] [--quota-file <json>] [--stop-reason TEXT] [--waves-run N] [--no-video] [--json]`
  - Writes `memory/briefs/YYYY-MM-DD.md` and `memory/briefs/latest.md` (`Needs your yes`, `Shipped overnight`, `Decisions made`, `Usage & headroom`, `Gardener summary`) plus `memory/briefs/YYYY-MM-DD.mp4` via pure-Python 5x7 PPM slides + `ffmpeg` (skips cleanly if `--no-video` or `ffmpeg` is unavailable).
- **Weekly recap (`weekly-recap`):**
  - `.agents/skills/night-run/weekly-recap [--repo <main>] [--date YYYY-MM-DD] [--quota-file <json>] [--print]`
  - Writes `memory/briefs/week-<date>.md` for the 7 days ending on `--date`: four numbers (merged with no changes, reworked, cost per job, weekly limit left), then Shipped, Learned (lessons and decisions quoted word for word) and Stuck, each line with its source. Fewer than 5 jobs shows counts, not percentages. 40 lines at most. Night-run writes it on Sundays.
- **Night loop (`night-run`):**
  - `.agents/skills/night-run/night-run [--repo <main>] [--max-waves 3] [--max-workers 2] [--tool claude|agy] [--weekly-reserve 20] [--five-hour-reserve 10] [--quota-file <json>] [--evening] [--dry-run] [--no-video] [--resume-paused] [--render-plist] [--json]`
  - `--resume-paused` runs `reins-board wake` before each wave, so jobs paused at the usage limit resume after the reset. Without it they wait for you. Add it to `--render-plist` to put it in the timer.
  - Runs `promote` -> `health` -> wave loop (`usage-gauge --check-headroom --strict` -> `dispatch` -> `enqueue` -> `merge-queue run`) -> `gardener` -> `morning-brief`. `--render-plist` emits macOS `launchd` XML templates for `~/Library/LaunchAgents/` without auto-installing.
- **TLA+ model (`spec/NightRun.tla`):**
  - Verified by `.agents/skills/formal-check/run .agents/skills/night-run/spec/NightRun.tla` (`ReserveNeverBreached`, `BriefWrittenOnStop`, `EventualNightEnd`).
