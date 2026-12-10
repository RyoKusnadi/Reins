---
name: upkeep
description: Try new AI models before using them, turn add-on security advisories into asks, check a new add-on's age, and tidy and back up the workshop.
---

# Upkeep

Settings live in `.reins/settings.json` under `upkeep`. Nothing here runs by itself: timers are printed with `--render-plist`, and installing one needs your yes.

## Tools

- **Model trial (`model-trial --tool agy|claude --model NEW --current OLD [--runs 3] --spend-ok`):**
  - Runs the Reviewer's planted and clean evals the given number of times on each model, and prints pass^k, pass rate and seconds per run side by side.
  - It says "keep OLD" when NEW scores lower. It never switches a model.
  - It refuses a name that isn't an exact ID (like `opus`), and refuses to start without `--spend-ok`, because every run costs money.
  - `model-trial retire-check` warns when a model in use retires within 60 days. It reads `retirements.json` here; models in use come from `REINS_MODEL_*`, `upkeep.models.in_use` and `--in-use`. Add dates only from the vendor's own notice.
- **Add-on watch (`addon-watch`):**
  - `upkeep.addon_watch.command` is your OSV-Scanner command, printing OSV JSON. Or pass `--file`. A `{pinned}` word becomes a file listing the add-ons pinned in `pins.lock`. You install the scanner; this never does.
  - Each affected package becomes one ask with source `upkeep`: a cleaned name, version and advisory ID. Advisory text never reaches an ask. Each one is filed once.
- **Add-on age (`addon-age npm|pypi|crates NAME [VERSION]`):**
  - Asks the registry whether the package exists and when the version came out. Refuses a missing package, or a version younger than `upkeep.addon_age.min_days` (3), unless `--security-fix`.
  - It exits 0 ok, 1 refused, 2 can't tell. Run it before you say yes to a new add-on.
- **Cleanup (`cleanup [--apply]`):**
  - A dry run unless `--apply`. It moves old logs (`log_days`, 14), untracked brief videos (`video_days`, 30) and the job copies of jobs that are done, clean, unlocked and fully merged into `.reins/trash/DATE/`, and lists them in `manifest.json`.
  - It never touches branches, unmerged, parked or unfinished jobs, dirty or locked copies, or notes.
  - `cleanup restore DATE` puts a day back.
  - `cleanup purge` deletes only logs and videos in trash older than `purge_days` (30), and only if `upkeep.cleanup.purge` is on.
  - `cleanup backup` writes a verified `git bundle` of every branch to `.reins/backups/`, keeps the last `keep_backups` (7), and says whether Time Machine skips the workshop.
  - `--render-plist` prints a weekly timer for cleanup and backup.

## Checks

`checks/model-trial.sh`, `checks/addon-watch.sh`, `checks/cleanup.sh`.
