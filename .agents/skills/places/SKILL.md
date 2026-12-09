---
name: places
description: Bring Reins to a new project, map its code, move the workshop to a new computer, set the language, and run the night across several projects.
---

# Places

## Tools

- **Set up a project (`reins-init --project DIR`):**
  - A dry run first. It shows the language, the test and lint commands, and the files it would add.
  - `--apply` runs each command once in the check sandbox, then writes only missing files: `AGENTS.md`, `CLAUDE.md`, `checks/run`, `checks/tests.sh`, `checks/lint.sh` and the notes folders.
  - It never edits a file that is there. Those changes, and every tripwire or hook, are listed as needing your yes.
  - What it wrote is in `.reins/manifest.json`. A second run changes nothing.
- **Map the code (`codebase-map --project DIR`):**
  - A draft `research/<project>-map.md` of 60 lines or fewer: commands, entry points, folders and the commit it was written at.
  - Only a human moves lines from it into `AGENTS.md`. A refresh keeps the "How it fits" section.
  - The Gardener flags a map when an entry point or command file has changed since its commit.
- **Move to a new computer (`reins-export`, then `reins-import`):**
  - `reins-export --repo DIR --out FILE` packs the history as a git bundle, the notes, the board, the timers and `SHA256SUMS`. The archive is private (0600) and never overwrites a file.
  - The secret scan runs on the history and on the archive's contents first. A secret or the canary stops it.
  - No keys, `.env` files, canary, job copies or AI logins go in.
  - `reins-import --archive FILE --into DIR` is a dry run first: the sums, the bundle and the scans again.
  - `--apply` makes a new main copy in an empty folder. Active jobs go back to ready with fresh job copies. Old job state is kept in `.reins/import/state/` for reading only. Import refuses a history with links where notes go, and never writes through a link. The sums catch damage, not tampering: import only archives you made.
  - Timers are written to `.reins/import/timers/` and not installed. Keys and logins are listed for you to enter again.
- **Language (`.reins/settings.json`):**
  - `{"language": {"plans": "id", "app": "id"}}`. English stays the plan that counts.
  - A translation sits next to it as `plans/<job>/plan.<code>.md`. `check-plan` makes it keep every section, table row and backtick span of `plan.md`.
  - `lock-job` and the done checks read only `plan.md`. The approval card shows both side by side.
  - The app's words come from `.reins/lang/app-<code>.json`, an object of English to translated text.
- **Several projects (`projects`):**
  - `projects add NAME DIR` and `projects list` keep `~/.reins/projects.json`. Each project keeps its own board.
  - `~/.reins/ledger.jsonl` is one ledger of tokens. A week starts Monday 00:00 UTC.
  - `projects night-run [-- night-run flags]` gives each wave to the project with ready work that used the fewest tokens this week.
  - `reins-app --projects` shows every project's jobs and tokens in one view.
  - run-job records the project in the job's state and refuses a job whose state names another project. The builder sandbox walls each builder into its own job copy.
