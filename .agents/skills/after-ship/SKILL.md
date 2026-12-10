---
name: after-ship
description: Try a job's app before it merges, watch errors after it ships and undo a bad ship, and turn trusted bug reports into asks.
---

# After it ships

All settings live in `.reins/settings.json`. Nothing here runs until a human sets it.

## Tools

- **Preview (`preview start|stop|sweep|list --job JOB`):**
  - Runs `preview.command` from the job copy, for example `["npm", "run", "dev", "--", "--port", "{port}"]`. `{port}` and `{data}` are filled in.
  - The app runs walled in by `preview.sb`: no network out, no secrets, no writes outside the job copy and a throwaway data folder.
  - It gets a clean environment: `HOME` in the throwaway folder, `REINS_PREVIEW_DATA` for its database, and only the fake keys in `preview.env`. Values that look like real keys are refused.
  - It must listen on 127.0.0.1 only. A wider listener stops it, at start or later.
  - A token gate in front: the link works on this Mac only, and ends after `preview.hours` (default 24).
  - The link shows on the job's page. Night runs sweep previews of merged, parked or expired jobs.
  - To open it from your phone, run `tailscale serve --bg <port>` yourself. That needs your yes.
- **Release watch (`release-watch`):**
  - For each job shipped in the last `watch_hours`, it compares errors in the `window_minutes` after the ship with the window before.
  - FAIL on a new error seen `min_events` times, or on errors growing `growth` times. It exits 1 on a FAIL and 2 when it can't tell.
  - `errors_command` prints the errors as JSON: a list of events with a `time` and a `title`, `message` or `signature`. Or pass `--errors-file`.
  - With `auto_undo` on, a FAIL that lasts `confirm_minutes` (15) runs `reins-board undo`. Only if the plan's lock allowed no database change, no other job shipped close by, and, when the errors name users or sessions, at least `min_sources` (3) of them saw it. Otherwise it asks you.
  - One alert per job per `cooldown_minutes`.
  - `--render-plist` prints a timer file. Installing it needs your yes.
- **Bug intake (`bug-intake`):**
  - `bug_intake.command` prints reports as JSON, like `gh issue list --json number,title,author`. Or pass `--file`.
  - Only authors in `bug_intake.authors` count. Crashes count only with `bug_intake.crashes` on.
  - Each title is cut short and quoted, with links, backticks and control characters taken out. Then it becomes an inbox ask with source `bug`.
  - Each report is filed once, and at most `daily_cap` a day. It never starts an AI: the ask waits for a plan and your yes like any other.

## Checks

`checks/preview.sh`, `checks/release-watch.sh`, `checks/bug-intake.sh`.
